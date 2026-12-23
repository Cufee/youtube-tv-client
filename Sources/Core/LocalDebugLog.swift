import Foundation
import YouTubeTVKit

/// Separate from DiagnosticsTrace and profiling. Neither file is uploaded or published to the launcher.
struct LocalDebugLog: Sendable {
    static let shared: Self = {
        var directory = URL.cachesDirectory
        #if os(macOS)
        directory.append(path: Bundle.main.bundleIdentifier ?? "YouTubeTV")
        #endif
        if ProcessInfo.isTestRun { directory.append(path: "Fixture") }
        return Self(directory: directory)
    }()

    enum Operation: String, Codable {
        case launch, recommendations, recommendationPage, playlists, subscriptions, likedVideos, history
        case historyPage, playlist, browse, search, next, pairing, listen, handshake, screenCommand
        case resolve, selectFormat, load, playback
    }

    enum Result: String, Codable {
        case started, retry, stopped, succeeded, finished, firstFrame, recovered
        case streamsUnavailable, noSDR, blocked, verificationRequired, loginRequired, ageRestricted, regionBlocked
        case invalidResponse, resolverUnavailable, network, http, expired, handshake, storage, relinkRequired
        case avPlayerFailed, mpvFailed, unknown
    }

    struct Event: Codable, Sendable {
        let timestamp: Date
        let operation: Operation
        let result: Result
        let code: Int?
        let attempt: UUID?
        var resolution: Resolution?
    }

    /// Persist only the kit's closed categories, flags and counts, never a server message or URL.
    struct Resolution: Codable, Sendable {
        let stage, category: String
        let playability, coreCode: String?
        let httpStatus: Int?
        let authenticated, hasHLS: Bool?
        let formatCount, directCount, cipherOnlyCount, resolvedCount: Int?

        init(_ report: YouTubeTVPlaybackFailure) {
            stage = report.stage.rawValue
            category = report.category.rawValue
            playability = report.playability?.rawValue
            coreCode = report.coreCode?.rawValue
            httpStatus = report.httpStatus
            authenticated = report.authenticated
            hasHLS = report.hasHLS
            formatCount = report.formatCount
            directCount = report.directCount
            cipherOnlyCount = report.cipherOnlyCount
            resolvedCount = report.resolvedCount
        }
    }

    struct Failure: Codable {
        let videoID: String
        let event: Event
    }

    let directory: URL
    private let writer = DispatchQueue(label: "Scanline.localDiagnostics", qos: .utility)

    /// Give pending writes a chance to finish before suspension, without waiting indefinitely for disk I/O.
    func flushBeforeSuspension() {
        let drained = DispatchWorkItem {}
        writer.async(execute: drained)
        _ = drained.wait(timeout: .now() + .milliseconds(100))
    }

    func record(_ operation: Operation, _ result: Result, attempt: UUID? = nil) {
        enqueue(Event(timestamp: Date(), operation: operation, result: result, code: nil, attempt: attempt))
    }

    // Map at the boundary. Never enqueue an Error, response body, URL, or user-facing message.
    func failed(_ operation: Operation, _ error: any Error) {
        let result: Result
        var code: Int?
        switch error {
        case is CancellationError: return
        case let url as URLError:
            if url.code == .cancelled { return }
            result = .network
            code = url.code.rawValue
        case PublicBrowseError.httpError(let status), LoungeError.invalidResponse(let status),
             YouTubeTVError.requestFailed(let status?, _):
            result = .http
            if (100...599).contains(status) { code = status }
        case PublicBrowseError.decodingFailed, YouTubeTVError.invalidResponse: result = .invalidResponse
        case LoungeError.unknownSession, LoungeError.tokenExpired, YouTubeTVError.sessionExpired: result = .expired
        case LoungeError.missingHandshakeSession: result = .handshake
        case LoungeError.storageUnavailable, LoungeError.unlinkFailed: result = .storage
        case LoungeError.relinkRequired: result = .relinkRequired
        case YouTubeTVError.network: result = .network
        case YouTubeTVError.notSignedIn, YouTubeTVError.signInExpired: result = .loginRequired
        default: result = .unknown
        }
        enqueue(Event(timestamp: Date(), operation: operation, result: result, code: code, attempt: nil))
    }

    static func resolutionResult(_ error: any Error) -> Result {
        guard let error = error as? StreamResolverError else { return .unknown }
        switch error {
        case .formatUnavailable: return .streamsUnavailable
        case .playbackBlocked: return .blocked
        case .verificationRequired: return .verificationRequired
        case .geoBlocked: return .regionBlocked
        case .ageRestricted: return .ageRestricted
        case .loginRequired: return .loginRequired
        case .decodingFailed: return .invalidResponse
        case .resolverUnavailable, .circuitOpen: return .resolverUnavailable
        }
    }

    func playbackFailed(_ operation: Operation, _ result: Result, attempt: UUID, videoID: String,
                        resolution: YouTubeTVPlaybackFailure? = nil) {
        let valid = videoID.utf8.count == 11 && WatchLink.isValidID(videoID)
        enqueue(Event(timestamp: Date(), operation: operation, result: result, code: nil, attempt: attempt,
                      resolution: resolution.map(Resolution.init)),
                failedID: valid ? videoID : nil)
    }

    private func enqueue(_ event: Event, failedID: String? = nil) {
        writer.async {
            let fm = FileManager.default
            try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
            if let failedID {
                append(Failure(videoID: failedID, event: event), to: "youtubetv-failures.json", limit: 50)
            }
            append(event, to: "youtubetv-debug.json", limit: 300)
        }
    }

    private func append<T: Codable>(_ entry: T, to name: String, limit: Int) {
        let file = directory.appending(path: name)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let previous: [T]
        do {
            previous = try decoder.decode([T].self, from: Data(contentsOf: file))
        } catch CocoaError.fileReadNoSuchFile {
            previous = []
        } catch is DecodingError {
            // An invalid cache cannot be extended. Start again on the next atomic write.
            previous = []
        } catch {
            return // Don't overwrite evidence we couldn't read.
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(Array(previous.suffix(limit - 1)) + [entry]) else { return }
        try? data.write(to: file, options: .atomic)
    }
}
