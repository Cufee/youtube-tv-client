#if os(macOS)
import Foundation
import os
import TVPlayerSound

/// Reads a video's sound ahead of the viewer, for the kit to level its voices.
@MainActor
final class VoiceFeed {
    /// The audio track's name.
    let track: String
    let leveler: VoiceLeveler
    /// The part of the video to have read, in seconds.
    private let wanted: OSAllocatedUnfairLock<Range<Double>>
    private let reading: Task<Void, Never>

    /// - Parameter track: Nil for the one that mpv plays by itself.
    init?(_ stream: ResolvedStream, track: String?, from position: Double) {
        guard let track = track ?? stream.separateAudio.first?.label, let source = stream.audioSource(track) else { return nil }
        self.track = track
        let leveler = VoiceLeveler(loudness: stream.loudness.tracks.first { $0.name == track }?.lufs ?? stream.loudness.video)
        let wanted = OSAllocatedUnfairLock(initialState: position..<position + VoiceReader.urgent)
        self.leveler = leveler
        self.wanted = wanted
        reading = Task.detached { await VoiceReader(source).read(into: leveler) { wanted.withLock { $0 } } }
    }

    isolated deinit { reading.cancel() }

    /// Follows the viewer, who is watching now.
    func follow(_ position: Double) {
        wanted.withLock { $0 = position..<position + 300 }
    }
}

private struct VoiceReader {
    /// The seconds ahead of the viewer to read at once. What follows comes at one piece a second.
    static let urgent = 30.0

    private struct Piece {
        let span: Range<Double>
        let url: URL
        let bytes: Range<Int>?
    }

    private let source: LoudnessScan.Source
    private let session: URLSession

    init(_ source: LoudnessScan.Source) {
        self.source = source
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForResource = 30
        configuration.urlCache = nil
        session = URLSession(configuration: configuration)
    }

    func read(into leveler: VoiceLeveler, wanted: @Sendable () -> Range<Double>) async {
        defer { session.invalidateAndCancel() }
        var track: (header: Data, pieces: [Piece])?
        var retry = 3.0
        while !Task.isCancelled {
            if track == nil { track = await open(source.location) }
            guard let header = track?.header, let pieces = track?.pieces else {
                try? await Task.sleep(for: .seconds(retry))
                retry = min(2 * retry, 60)
                continue
            }
            let wanted = wanted()
            guard let next = pieces.firstIndex(where: { $0.span.overlaps(wanted) }) else {
                try? await Task.sleep(for: .milliseconds(250))
                continue
            }
            guard let data = await get(pieces[next].url, pieces[next].bytes) else {
                // The others come first now.
                track?.pieces.append(pieces[next])
                track?.pieces.remove(at: next)
                try? await Task.sleep(for: .seconds(5))
                continue
            }
            track?.pieces.remove(at: next)
            let isUrgent = pieces[next].span.lowerBound < wanted.lowerBound + Self.urgent
            var rest = header + data
            _ = TrackDecoder.decode { buffer in
                let part = rest.prefix(buffer.count)
                part.copyBytes(to: buffer)
                rest.removeFirst(part.count)
                return part.count
            } sound: { leveler.add($0, at: $1, sampleRate: $2, channels: $3) }
            if !isUrgent { try? await Task.sleep(for: .seconds(1)) }
        }
    }

    private func open(_ location: LoudnessScan.Source.Location) async -> (header: Data, pieces: [Piece])? {
        switch location {
        case .rendition:
            // AVPlayer's. mpv has the playlist itself.
            return nil
        case .playlist(let media):
            guard let lines = await playlist(media) else { return nil }
            var header: (url: URL, bytes: Range<Int>?)?
            var pieces: [Piece] = [], start = 0.0, length = 0.0, bytes: Range<Int>?
            for line in lines {
                if line.hasPrefix("#EXT-X-MAP:") {
                    guard let url = LoudnessScan.attribute("URI", in: line).flatMap({ URL(string: $0, relativeTo: media) }) else { return nil }
                    let range = LoudnessScan.attribute("BYTERANGE", in: line)?.split(separator: "@").compactMap { Int($0) }
                    header = (url, range.flatMap { $0.count == 2 ? $0[1]..<$0[1] + $0[0] : nil })
                } else if line.hasPrefix("#EXTINF:") {
                    length = Double(line.dropFirst("#EXTINF:".count).prefix { $0 != "," }) ?? 0
                } else if line.hasPrefix("#EXT-X-BYTERANGE:") {
                    bytes = LoudnessScan.range(in: line)
                } else if !line.hasPrefix("#"), let url = URL(string: String(line), relativeTo: media) {
                    pieces.append(Piece(span: start..<start + length, url: url, bytes: bytes))
                    start += length
                    bytes = nil
                }
            }
            // A header without a range of its own is the start of the pieces' one file.
            guard let header, let data = await get(header.url, header.bytes ?? pieces.first?.bytes.map { 0..<$0.lowerBound }) else { return nil }
            return (data, pieces)
        case .file(let url):
            guard let head = await get(url, 0..<256 << 10), let index = Self.index(of: head) else { return nil }
            return (head.prefix(index.header), index.pieces.map { Piece(span: $0.span, url: url, bytes: $0.bytes) })
        }
    }

    /// An MP4's `sidx` box: where each part of the file is, and what time it holds.
    static func index(of head: Data) -> (header: Int, pieces: [(span: Range<Double>, bytes: Range<Int>)])? {
        func number(_ offset: Int, _ count: Int = 4) -> Int? {
            guard offset + count <= head.count else { return nil }
            return head[head.startIndex + offset..<head.startIndex + offset + count].reduce(0) { $0 << 8 | Int($1) }
        }
        var box = 0
        while let size = number(box), size >= 8, let kind = number(box + 4) {
            defer { box += size }
            guard kind == 0x7369_6478 else { continue }
            guard let version = number(box + 8, 1), let scale = number(box + 16), scale > 0 else { return nil }
            let wide = version == 0 ? 4 : 8, entries = box + 20 + 2 * wide
            guard let first = number(box + 20, wide), let gap = number(box + 20 + wide, wide), let count = number(entries + 2, 2) else { return nil }
            var time = first, offset = box + size + gap
            var pieces: [(span: Range<Double>, bytes: Range<Int>)] = []
            for i in 0..<count {
                guard let bytes = number(entries + 4 + 12 * i), bytes >> 31 == 0, let length = number(entries + 8 + 12 * i) else { return nil }
                pieces.append((Double(time) / Double(scale)..<Double(time + length) / Double(scale), offset..<offset + bytes))
                time += length
                offset += bytes
            }
            return (box, pieces)
        }
        return nil
    }

    private func playlist(_ url: URL) async -> [Substring]? {
        await get(url).map { String(decoding: $0, as: UTF8.self).split(separator: "\n") }
    }

    private func get(_ url: URL, _ bytes: Range<Int>? = nil) async -> Data? {
        var request = URLRequest(url: url)
        for (name, value) in source.headers { request.setValue(value, forHTTPHeaderField: name) }
        if let bytes { request.setValue("bytes=\(bytes.lowerBound)-\(bytes.upperBound - 1)", forHTTPHeaderField: "Range") }
        guard let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == (bytes == nil ? 200 : 206) else { return nil }
        return data
    }
}
#endif
