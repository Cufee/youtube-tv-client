import CryptoKit
import Foundation

public enum SponsorBlockCategory: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case sponsor
    case selfpromo
    case interaction
    case intro
    case outro
    case preview
    case filler
    case musicOfftopic = "music_offtopic"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .sponsor: return "Sponsor"
        case .selfpromo: return "Unpaid / Self-Promotion"
        case .interaction: return "Subscribe / Like Reminder"
        case .intro: return "Intermission / Intro"
        case .outro: return "Endcards / Credits"
        case .preview: return "Preview / Recap"
        case .filler: return "Filler Tangent"
        case .musicOfftopic: return "Non-Music Section"
        }
    }

    /// Standard SponsorBlock timeline marker hex color.
    public var markerHex: String {
        switch self {
        case .sponsor: return "#00D400"
        case .selfpromo: return "#FFFF00"
        case .interaction: return "#CC00FF"
        case .intro: return "#00FFFF"
        case .outro: return "#0202ED"
        case .preview: return "#008FD6"
        case .filler: return "#7300FF"
        case .musicOfftopic: return "#FF9900"
        }
    }

    public static let defaultEnabled: Set<SponsorBlockCategory> = [
        .sponsor, .selfpromo, .interaction, .intro, .outro
    ]
}

public struct SponsorBlockSegment: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public let category: SponsorBlockCategory
    public let startSeconds: Double
    public let endSeconds: Double
    public let actionType: String

    public init(
        id: String,
        category: SponsorBlockCategory,
        startSeconds: Double,
        endSeconds: Double,
        actionType: String = "skip"
    ) {
        self.id = id
        self.category = category
        self.startSeconds = startSeconds
        self.endSeconds = endSeconds
        self.actionType = actionType
    }

    public var durationSeconds: Double {
        max(0, endSeconds - startSeconds)
    }

    public func contains(positionSeconds: Double) -> Bool {
        positionSeconds >= startSeconds && positionSeconds < endSeconds - 0.35
    }
}

public struct SponsorBlockSkipNotice: Equatable, Sendable {
    public let segment: SponsorBlockSegment
    public let skippedFromSeconds: Double

    public init(segment: SponsorBlockSegment, skippedFromSeconds: Double) {
        self.segment = segment
        self.skippedFromSeconds = skippedFromSeconds
    }
}

/// Privacy-preserving SponsorBlock client using the SHA-256 4-character hash prefix API
/// (`GET /api/skipSegments/{sha256Prefix4}`). Never sends full video IDs or Google credentials.
public actor SponsorBlockClient {
    public static let defaultBaseURL = URL(string: "https://sponsor.ajay.app")!

    private var baseURL: URL
    private let session: URLSession
    private var cache: [String: (fetchedAt: Date, segments: [SponsorBlockSegment])] = [:]
    private let cacheTTLSeconds: TimeInterval

    public init(
        baseURL: URL = SponsorBlockClient.defaultBaseURL,
        session: URLSession? = nil,
        cacheTTLSeconds: TimeInterval = 1800
    ) {
        self.baseURL = baseURL
        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 6
            config.timeoutIntervalForResource = 8
            self.session = URLSession(configuration: config)
        }
        self.cacheTTLSeconds = cacheTTLSeconds
    }

    public func updateBaseURL(_ url: URL) {
        baseURL = url
        cache.removeAll()
    }

    public func invalidateCache() {
        cache.removeAll()
    }

    /// Computes the lowercase 4-hex-character SHA-256 prefix required by SponsorBlock's private lookup API.
    public nonisolated static func sha256Prefix(for videoID: String, length: Int = 4) -> String {
        let digest = SHA256.hash(data: Data(videoID.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return String(hex.prefix(max(4, min(32, length))))
    }

    /// Fetches skip segments for `videoID`. Never throws on 404 (meaning no community segments exist).
    public func fetchSegments(
        videoID: String,
        categories: Set<SponsorBlockCategory> = Set(SponsorBlockCategory.allCases),
        now: Date = Date()
    ) async -> [SponsorBlockSegment] {
        guard !videoID.isEmpty, !categories.isEmpty else { return [] }

        if let cached = cache[videoID], now.timeIntervalSince(cached.fetchedAt) < cacheTTLSeconds {
            return cached.segments.filter { categories.contains($0.category) }
        }

        let prefix = Self.sha256Prefix(for: videoID)
        let allCategoryNames = SponsorBlockCategory.allCases.map(\.rawValue)
        guard let catJSONData = try? JSONSerialization.data(withJSONObject: allCategoryNames),
              let catJSON = String(data: catJSONData, encoding: .utf8),
              var comps = URLComponents(
                url: baseURL.appendingPathComponent("api/skipSegments/\(prefix)"),
                resolvingAgainstBaseURL: false
              )
        else {
            return []
        }

        comps.queryItems = [
            URLQueryItem(name: "categories", value: catJSON),
            URLQueryItem(name: "actionTypes", value: #"["skip"]"#)
        ]
        guard let url = comps.url else { return [] }

        var req = URLRequest(url: url, timeoutInterval: 6)
        req.httpMethod = "GET"
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("YouTubeTV/0.1 (Apple TV; tvOS)", forHTTPHeaderField: "User-Agent")

        guard let (data, response) = try? await session.data(for: req),
              let http = response as? HTTPURLResponse
        else {
            return []
        }

        if http.statusCode == 404 {
            cache[videoID] = (now, [])
            return []
        }
        guard (200..<300).contains(http.statusCode) else {
            return []
        }

        let allSegments = Self.parseHashPrefixResponse(data: data, videoID: videoID)
        cache[videoID] = (now, allSegments)
        return allSegments.filter { categories.contains($0.category) }
    }

    /// Pure parser for SponsorBlock `/api/skipSegments/{hashPrefix}` JSON payloads.
    public nonisolated static func parseHashPrefixResponse(
        data: Data,
        videoID: String
    ) -> [SponsorBlockSegment] {
        guard let entries = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return []
        }
        var results: [SponsorBlockSegment] = []
        var seen = Set<String>()

        for entry in entries {
            guard (entry["videoID"] as? String) == videoID,
                  let rawSegments = entry["segments"] as? [[String: Any]]
            else { continue }

            for seg in rawSegments {
                let actionType = (seg["actionType"] as? String) ?? "skip"
                guard actionType == "skip",
                      let catRaw = seg["category"] as? String,
                      let category = SponsorBlockCategory(rawValue: catRaw),
                      let span = seg["segment"] as? [Any],
                      span.count >= 2,
                      let start = numericValue(span[0]),
                      let end = numericValue(span[1]),
                      end > start + 0.5
                else { continue }

                let uuid = (seg["UUID"] as? String) ?? "\(catRaw)-\(Int(start))-\(Int(end))"
                guard seen.insert(uuid).inserted else { continue }
                results.append(
                    SponsorBlockSegment(
                        id: uuid,
                        category: category,
                        startSeconds: start,
                        endSeconds: end,
                        actionType: actionType
                    )
                )
            }
        }
        return results.sorted { $0.startSeconds < $1.startSeconds }
    }

    /// Returns the first enabled, not-yet-skipped segment containing `positionSeconds`.
    public nonisolated static func nextSegmentToSkip(
        at positionSeconds: Double,
        segments: [SponsorBlockSegment],
        enabledCategories: Set<SponsorBlockCategory>,
        alreadySkippedIDs: Set<String>
    ) -> SponsorBlockSegment? {
        for seg in segments {
            guard enabledCategories.contains(seg.category),
                  !alreadySkippedIDs.contains(seg.id),
                  seg.contains(positionSeconds: positionSeconds)
            else { continue }
            return seg
        }
        return nil
    }

    private nonisolated static func numericValue(_ value: Any) -> Double? {
        if let d = value as? Double { return d }
        if let i = value as? Int { return Double(i) }
        if let n = value as? NSNumber { return n.doubleValue }
        return nil
    }
}
