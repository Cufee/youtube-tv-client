import Foundation
import TVPlayerKit

/// Reads an audio track beside playback for its loudness and highest peak.
///
/// It asks for one piece of about ten seconds of sound at a time, and only while playback has enough buffered.
/// For a peak it needs the whole track, at most one piece a second. Without the peak it only needs the loudness, and
/// soon, so it reads a few pieces. After a failed request it stops instead of asking again.
final class LoudnessScan: @unchecked Sendable {
    struct Source: Equatable, Sendable {
        enum Location: Equatable, Sendable {
            /// A rendition by its name in a master playlist.
            case rendition(String, master: URL)
            /// A rendition's own playlist.
            case playlist(URL)
            case file(URL)
        }
        let location: Location
        let headers: [String: String]
    }

    struct Result: Codable, Equatable, Sendable {
        /// In LUFS.
        let loudness: Double
        /// In dBTP. Nil when only a few pieces were read.
        let peak: Double?
    }

    private struct Piece {
        let url: URL
        var range: Range<Int>?
    }

    private static let chunk = 256 << 10
    private static let limit = 4 << 20

    /// Whether it reads the whole track, for its peak.
    let isWhole: Bool
    private let headers: [String: String]
    private let session: URLSession
    private let condition = NSCondition()
    private var isAllowed = false
    private var isCancelled = false
    private var task: URLSessionDataTask?
    private var lastRequest = Date.distantPast
    /// What is still to be read, and the piece being decoded.
    private var pieces: ArraySlice<Piece> = []
    private var file: (url: URL, offset: Int, length: Int?)?
    private var data = Data()
    private var failed = false

    init(_ source: Source, isWhole: Bool, completion: @escaping @MainActor (Result?) -> Void) {
        self.isWhole = isWhole
        headers = source.headers
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForResource = 30
        configuration.urlCache = nil
        session = URLSession(configuration: configuration)
        DispatchQueue(label: "youtubetv.loudness", qos: .utility).async { [self] in
            let result = open(source.location) ? measure() : nil
            session.finishTasksAndInvalidate()
            Task { @MainActor in
                if !condition.withLock({ isCancelled }) { completion(result) }
            }
        }
    }

    func cancel() {
        condition.withLock {
            isCancelled = true
            task?.cancel()
            condition.broadcast()
        }
    }

    func setAllowed(_ allowed: Bool) {
        condition.withLock {
            isAllowed = allowed
            condition.broadcast()
        }
    }

    // MARK: - Reading

    private func open(_ location: Source.Location) -> Bool {
        switch location {
        case .file(let url):
            file = (url, 0, nil)
        case .rendition(let name, let master):
            guard waitForTurn(), let text = playlist(master),
                  let line = text.first(where: { $0.hasPrefix("#EXT-X-MEDIA:") && Self.attribute("NAME", in: $0) == name }),
                  let media = Self.attribute("URI", in: line).flatMap({ URL(string: $0, relativeTo: master) }) else { return false }
            return open(.playlist(media))
        case .playlist(let media):
            guard let lines = playlist(media),
                  let map = lines.first(where: { $0.hasPrefix("#EXT-X-MAP:") }),
                  let header = Self.attribute("URI", in: map).flatMap({ URL(string: $0, relativeTo: media) }) else { return false }
            // Every range is of the one file that also holds the header.
            let ranges = lines.filter { $0.hasPrefix("#EXT-X-BYTERANGE:") }.compactMap(Self.range)
            if let first = ranges.first {
                if isWhole { file = (header, 0, nil) } else {
                    pieces = [Piece(url: header, range: 0..<first.lowerBound)] + Self.spread(ranges.map { Piece(url: header, range: $0) })[...]
                }
            } else {
                let sound = lines.filter { !$0.hasPrefix("#") }.compactMap { URL(string: String($0), relativeTo: media).map { Piece(url: $0) } }
                pieces = [Piece(url: header)] + (isWhole ? sound : Self.spread(sound))[...]
            }
        }
        return true
    }

    private func playlist(_ url: URL) -> [Substring]? {
        get(url).flatMap { String(data: $0.data, encoding: .utf8) }?.split(separator: "\n")
    }

    static func attribute(_ name: String, in line: Substring) -> String? {
        guard let start = line.firstRange(of: "\(name)=\"")?.upperBound,
              let end = line[start...].firstIndex(of: "\"") else { return nil }
        return String(line[start..<end])
    }

    static func range(in line: Substring) -> Range<Int>? {
        let numbers = line.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
        return numbers.count == 2 ? numbers[1]..<numbers[1] + numbers[0] : nil
    }

    /// Eight pieces from all over the track, as an intro says little about the rest.
    private static func spread(_ pieces: [Piece]) -> [Piece] {
        pieces.count <= 8 ? pieces : (0..<8).map { pieces[(2 * $0 + 1) * pieces.count / 16] }
    }

    private func waitForTurn() -> Bool {
        condition.withLock {
            while !isCancelled {
                let next = lastRequest.addingTimeInterval(isWhole ? 1 : 0)
                if !isAllowed { condition.wait() } else if next > .now { condition.wait(until: next) } else { break }
            }
            lastRequest = .now
            return !isCancelled
        }
    }

    private func get(_ url: URL, range: Range<Int>? = nil) -> (data: Data, response: HTTPURLResponse)? {
        var request = URLRequest(url: url)
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        if let range { request.setValue("bytes=\(range.lowerBound)-\(range.upperBound - 1)", forHTTPHeaderField: "Range") }
        let done = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var answer: (Data, HTTPURLResponse)?
        let started = condition.withLock {
            guard !isCancelled else { return false }
            task = session.dataTask(with: request) { data, response, _ in
                if let data, let response = response as? HTTPURLResponse { answer = (data, response) }
                done.signal()
            }
            task?.resume()
            return true
        }
        guard started else { return nil }
        done.wait()
        guard let answer, answer.1.statusCode == (range == nil ? 200 : 206), answer.0.count <= Self.limit else { return nil }
        return answer
    }

    /// The next piece of the track; nil at its end.
    private func nextPiece() -> Data? {
        if let next = pieces.first {
            guard waitForTurn(), let piece = get(next.url, range: next.range) else { failed = true; pieces = []; return nil }
            pieces.removeFirst()
            return piece.data
        }
        // Without its index, a file can only be read from the start. Its first minute has to do.
        guard let file, !failed, file.offset < min(file.length ?? .max, isWhole ? .max : 4 * Self.chunk) else { return nil }
        guard waitForTurn(), let piece = get(file.url, range: file.offset..<min(file.offset + Self.chunk, file.length ?? .max)),
              !piece.data.isEmpty,
              let length = piece.response.value(forHTTPHeaderField: "Content-Range")?.split(separator: "/").last.flatMap({ Int($0) }) else {
            failed = true
            return nil
        }
        self.file = (file.url, file.offset + piece.data.count, length)
        return piece.data
    }

    private func read(into bytes: UnsafeMutableRawBufferPointer) -> Int {
        if data.isEmpty { data = nextPiece() ?? Data() }
        let count = min(data.count, bytes.count)
        data.prefix(count).copyBytes(to: bytes)
        data = data.dropFirst(count)
        return count
    }

    // MARK: - Measuring

    private func measure() -> Result? {
        var meter: LoudnessMeter?
        let isAtEnd = TrackDecoder.decode(reading: read) { samples, _, rate, channels in
            if meter == nil { meter = LoudnessMeter(sampleRate: rate, channels: channels == 1 ? [.both] : [.front, .front]) }
            meter?.add(samples)
        }
        guard let isAtEnd, !isWhole || isAtEnd && !failed, let loudness = meter?.integrated, let peak = meter?.truePeak else { return nil }
        return Result(loudness: loudness, peak: isWhole ? peak : nil)
    }
}

/// The newest measurements, so that a video plays at its level from the start the next time.
struct LoudnessMemory {
    private struct Entry: Codable {
        let video: String
        let track: String
        /// What YouTube measured. It tells copies of a track apart whose names changed places.
        let lufs: Double?
        let result: LoudnessScan.Result

        func isFor(_ video: String, _ track: AudioLoudness.Track) -> Bool {
            self.video == video && self.track == track.name && lufs == track.lufs
        }
    }
    #if os(macOS)
    // The entries before had peaks from a few pieces.
    private static let key = "measured_loudness_2"
    #else
    private static let key = "measured_loudness"
    #endif

    private let defaults: UserDefaults
    private var entries: [Entry]

    init(defaults: UserDefaults) {
        self.defaults = defaults
        entries = defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode([Entry].self, from: $0) } ?? []
    }

    func result(video: String, track: AudioLoudness.Track) -> LoudnessScan.Result? {
        entries.first { $0.isFor(video, track) }?.result
    }

    mutating func save(_ result: LoudnessScan.Result, video: String, track: AudioLoudness.Track) {
        entries.removeAll { $0.isFor(video, track) }
        entries = (entries + [Entry(video: video, track: track.name, lufs: track.lufs, result: result)]).suffix(300)
        defaults.set(try? JSONEncoder().encode(entries), forKey: Self.key)
    }
}
