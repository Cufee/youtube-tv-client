#if os(macOS)
import AppKit

/// Publishes a bundle-specific JSON feed and thumbnails only to a configured launcher.
@MainActor
final class TopShelfPublisher {
    static let shared = TopShelfPublisher()
    let bundleID: String
    private let folder: URL
    private let artFolder: URL
    private var feedFile: URL { folder.appendingPathComponent("\(bundleID).json") }
    private var accountGeneration = 0
    private var savedArt: Set<String> = []

    private init?() {
        guard !ProcessInfo.isTestRun, let id = Bundle.main.bundleIdentifier, !id.isEmpty,
              let path = Bundle.main.object(forInfoDictionaryKey: "ExternalLauncherFeedPath") as? String,
              path.hasPrefix("/") || path.hasPrefix("~/") else { return nil }
        bundleID = id
        folder = URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
        artFolder = folder.appendingPathComponent(id, isDirectory: true)
        // Recover only this feed's own thumbnails, not other files in the same folder.
        if let data = try? Data(contentsOf: feedFile),
           let feed = try? JSONDecoder().decode(TopShelfFeed.self, from: data) {
            for card in feed.sections.flatMap(\.items) {
                guard let url = URL(string: card.link), WatchLink(url: url)?.videoID == card.id,
                      card.image == artFile(card.id).path else { continue }
                savedArt.insert(card.id)
            }
        }
    }

    /// What the feed on disk holds, so an unchanged shelf is not written again.
    private var written: [TopShelfFeed.Section]?
    /// What Home last offered, kept for while it is reloading or cannot be reached: Continue
    /// Watching is still written then, beside the Up Next the shelf already shows.
    private var lastUpNext: [YouTubeVideo]?

    /// Replace the old feed immediately, even if the next account's Home never loads.
    func clearAccount() {
        accountGeneration += 1
        lastUpNext = nil
        written = nil
        write([])
        // If the replacement failed (e.g. no space), don't leave the old cards on disk.
        if written == nil, (try? feedFile.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
            try? FileManager.default.removeItem(at: feedFile)
        }
    }

    private func upNext(_ appState: AppState) -> [YouTubeVideo]? {
        guard !appState.isChangingAccount else { return nil }
        if let next = appState.topShelfUpNext { lastUpNext = next }
        return lastUpNext.map(appState.filterVideos)
    }

    /// Writes the feed whenever Continue Watching or what Home offers next changes.
    func follow(_ appState: AppState) {
        withObservationTracking {
            _ = appState.isChangingAccount
            _ = appState.availableContinueWatching
            _ = appState.topShelfUpNext
        } onChange: {
            Task { @MainActor in
                self.follow(appState)
                await self.publish(from: appState)
            }
        }
    }

    /// Saves the thumbnails the feed's cards still lack, then writes the feed.
    func publish(from appState: AppState) async {
        guard let next = upNext(appState) else { return }
        let generation = accountGeneration
        let watching = appState.topShelfContinueWatching
        var addresses: [String: String] = [:]
        for video in next { addresses[video.id] = video.thumbnailURL }
        for record in watching { addresses[record.videoID] = record.thumbnailURL ?? addresses[record.videoID] }
        let cards = TopShelfFeed.sections(continueWatching: watching, upNext: next, imagePath: { _ in nil }).flatMap(\.items)
        try? FileManager.default.createDirectory(at: artFolder, withIntermediateDirectories: true)
        for card in cards where !FileManager.default.fileExists(atPath: artFile(card.id).path) {
            guard let address = addresses[card.id].flatMap(URL.init(string:)) else { continue }
            let image = await ImagePipeline.shared.image(for: address, maxPixelSize: ArtworkSize.thumbnail)?.bitmap
            guard generation == accountGeneration else { return }
            guard let image, let jpeg = cardJPEG(image) else { continue }
            do {
                try jpeg.write(to: artFile(card.id), options: .withoutOverwriting)
                savedArt.insert(card.id)
            } catch { continue }
        }
        publishNow(from: appState)
    }

    /// Writes the feed at once with the thumbnails already saved, for when the app is quitting
    /// and nothing can be waited for. It reads the lists again, so of two writes that overlap
    /// the later one never puts back an older shelf.
    func publishNow(from appState: AppState) {
        guard let next = upNext(appState) else { return }
        let sections = TopShelfFeed.sections(continueWatching: appState.topShelfContinueWatching, upNext: next) { id in
            savedArt.contains(id) && FileManager.default.fileExists(atPath: artFile(id).path) ? artFile(id).path : nil
        }
        write(sections)
    }

    private func write(_ sections: [TopShelfFeed.Section]) {
        // Include thumbnails already saved by an overlapping publish, even before it wrote a feed.
        let kept = Set(sections.flatMap(\.items).map(\.id))
        for id in savedArt.subtracting(kept) {
            let file = artFile(id)
            if (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                try? FileManager.default.removeItem(at: file)
            }
            savedArt.remove(id)
        }
        guard sections != written else { return }
        let feed = TopShelfFeed(updated: ISO8601DateFormatter().string(from: Date()), sections: sections)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            // Atomic so the launcher never reads half a file.
            try encoder.encode(feed).write(to: feedFile, options: .atomic)
            written = sections
        } catch {
            return
        }
    }

    private func artFile(_ videoID: String) -> URL {
        artFolder.appendingPathComponent("\(videoID).jpg")
    }

    /// The thumbnail as a JPEG for a 16:9 card. YouTube's 4:3 thumbnails carry black bars above
    /// and below the picture, which are cut off.
    private func cardJPEG(_ image: CGImage) -> Data? {
        let height = min(image.height, image.width * 9 / 16)
        let picture = CGRect(x: 0, y: (image.height - height) / 2, width: image.width, height: height)
        guard let cropped = image.cropping(to: picture) else { return nil }
        return NSBitmapImageRep(cgImage: cropped).representation(using: .jpeg, properties: [.compressionFactor: 0.85])
    }
}
#endif
