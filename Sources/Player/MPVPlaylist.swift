import Foundation
import Synchronization

#if canImport(Libmpv)
import Libmpv
#else
import MPVKit
#endif

/// Hands mpv one of Core's media playlists as an edit list. To start in the middle, mpv's HLS reader first fetches the
/// beginning; an edit list needs the header alone.
enum MPVPlaylist {
    static let scheme = "playlist"

    /// The address mpv opens for this playlist. An edit list has no byte ranges, so such a playlist stays HLS.
    static func address(_ url: URL, of playlist: String) -> URL {
        playlist.contains("#EXT-X-MAP:") && !playlist.contains("#EXT-X-BYTERANGE:") ? replacingScheme(of: url, with: scheme) : url
    }

    static func source(_ address: URL) -> URL {
        address.scheme == scheme ? replacingScheme(of: address, with: "http") : address
    }

    private static func replacingScheme(of url: URL, with scheme: String) -> URL {
        var parts = URLComponents(url: url, resolvingAgainstBaseURL: true)
        parts?.scheme = scheme
        return parts?.url ?? url
    }

    static func editList(_ playlist: String, at url: URL) -> String? {
        func entry(_ address: Substring, _ scheme: String) -> String? {
            URL(string: String(address), relativeTo: url).map {
                let address = replacingScheme(of: $0, with: scheme).absoluteString
                return "%\(address.utf8.count)%\(address)"
            }
        }
        let lines = playlist.split(whereSeparator: \.isNewline)
        guard let map = lines.first(where: { $0.hasPrefix("#EXT-X-MAP:") }).flatMap({ LoudnessScan.attribute("URI", in: $0) }),
              // mpv buffers as for a network stream if it opens the header itself.
              let header = entry(Substring(map), "http") else { return nil }
        var list = "# mpv EDL v0\n!mp4_dash,init=\(header)\n"
        var length: Substring = ""
        for line in lines {
            if line.hasPrefix("#EXTINF:") {
                length = line.dropFirst("#EXTINF:".count).prefix { $0 != "," }
            } else if !line.hasPrefix("#"), let piece = entry(line, scheme) {
                list += "\(piece),length=\(length)\n"
            }
        }
        return list
    }
}

/// Fetches those playlists and their pieces for mpv, which gives a video up when a piece can't be loaded.
final class MPVPieceLoader: Sendable {
    private let isPatient = Mutex(false)
    private let lastFailure = Mutex<ContinuousClock.Instant?>(nil)

    var failedJustNow: Bool { lastFailure.withLock { $0.map { ContinuousClock.now - $0 < .seconds(10) } ?? false } }

    /// Before the first picture, a start that fails soon can begin again with new addresses. Later, the network may come back.
    func setPatient(_ patient: Bool) { isPatient.withLock { $0 = patient } }

    /// The caller keeps the loader for as long as `handle`.
    func register(with handle: OpaquePointer) {
        mpv_stream_cb_add_ro(handle, MPVPlaylist.scheme, Unmanaged.passUnretained(self).toOpaque()) { loader, address, info in
            guard let loader, let info, let url = address.flatMap({ URL(string: String(cString: $0)) }) else {
                return MPV_ERROR_LOADING_FAILED.rawValue
            }
            let reader = Reader(MPVPlaylist.source(url), for: Unmanaged<MPVPieceLoader>.fromOpaque(loader).takeUnretainedValue())
            info.pointee.cookie = Unmanaged.passRetained(reader).toOpaque()
            info.pointee.read_fn = { Unmanaged<Reader>.fromOpaque($0!).takeUnretainedValue().read(into: $1!, count: Int($2)) }
            info.pointee.cancel_fn = { Unmanaged<Reader>.fromOpaque($0!).takeUnretainedValue().cancel() }
            info.pointee.close_fn = { Unmanaged<Reader>.fromOpaque($0!).release() }
            return 0
        }
    }

    /// mpv reads it on one thread, and cancels on any.
    private final class Reader: @unchecked Sendable {
        private static let session = {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.urlCache = nil
            return URLSession(configuration: configuration)
        }()

        private let url: URL
        private let loader: MPVPieceLoader
        private var rest: Data?
        private let request = Mutex<(task: URLSessionTask?, isCancelled: Bool)>((nil, false))
        private let cancelled = DispatchSemaphore(value: 0)

        init(_ url: URL, for loader: MPVPieceLoader) {
            self.url = url
            self.loader = loader
        }

        func read(into buffer: UnsafeMutablePointer<CChar>, count: Int) -> Int64 {
            if rest == nil { rest = load() }
            guard let part = rest?.prefix(count) else { return -1 }
            part.copyBytes(to: UnsafeMutableRawBufferPointer(start: buffer, count: count))
            rest?.removeFirst(part.count)
            return Int64(part.count)
        }

        func cancel() {
            request.withLock {
                $0.isCancelled = true
                $0.task?.cancel()
            }
            cancelled.signal()
        }

        private func load() -> Data? {
            let start = ContinuousClock.now
            repeat {
                if let data = fetch() {
                    guard url.pathExtension == "m3u8" else { return data }
                    return MPVPlaylist.editList(String(decoding: data, as: UTF8.self), at: url).map { Data($0.utf8) }
                }
                loader.lastFailure.withLock { $0 = .now }
                guard ContinuousClock.now - start < .seconds(loader.isPatient.withLock { $0 } ? 60 : 3) else { return nil }
                _ = cancelled.wait(timeout: .now() + 0.5)
            } while !request.withLock(\.isCancelled)
            return nil
        }

        private func fetch() -> Data? {
            let answer = Mutex<Data?>(nil)
            let done = DispatchSemaphore(value: 0)
            let task = Self.session.dataTask(with: url) { data, response, _ in
                if (response as? HTTPURLResponse)?.statusCode == 200 { answer.withLock { $0 = data } }
                done.signal()
            }
            guard request.withLock({ $0.task = task; return !$0.isCancelled }) else { return nil }
            task.resume()
            done.wait()
            return answer.withLock { $0 }
        }
    }
}
