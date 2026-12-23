import Foundation
import ImageIO
import SwiftUI


/// Downsampling, memory + disk cached image pipeline tuned for 60 fps Apple TV shelves.
/// - Synchronous `NSCache` read so tab switches / scrolling back draw in the same frame
/// - Off-actor ImageIO downsampling at ≥1.2× focused display size
/// - `@State` image retention in `CachedArtworkView` so `NSCache` eviction never blanks visible cards
public actor ImagePipeline {
    public static let shared = ImagePipeline()

    private nonisolated(unsafe) let cache = NSCache<NSString, PlatformImage>()
    private let session: URLSession
    private var inFlight: [String: Task<PlatformImage?, Never>] = [:]

    public init() {
        cache.countLimit = 400
        cache.totalCostLimit = 150 * 1024 * 1024

        let config = URLSessionConfiguration.default
        // Named by its full path under the user's Caches. A bare name lands there on tvOS, but
        // on the Mac it is relative to the working directory, which may not be writable.
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        config.urlCache = URLCache(
            memoryCapacity: 32 * 1024 * 1024,
            diskCapacity: 512 * 1024 * 1024,
            directory: caches
                .appendingPathComponent(Bundle.main.bundleIdentifier ?? "YouTubeTV", isDirectory: true)
                .appendingPathComponent("YouTubeTVImageCache", isDirectory: true)
        )
        config.requestCachePolicy = .returnCacheDataElseLoad
        config.httpMaximumConnectionsPerHost = 6
        self.session = URLSession(configuration: config)
    }

    private nonisolated static func bucket(_ maxPixelSize: CGFloat) -> Int {
        Int((maxPixelSize / 100.0).rounded(.up) * 100.0)
    }

    public nonisolated func cachedImage(for url: URL, maxPixelSize: CGFloat) -> PlatformImage? {
        cache.object(forKey: "\(url.absoluteString)#\(Self.bucket(maxPixelSize))" as NSString)
    }

    public func image(for url: URL, maxPixelSize: CGFloat) async -> PlatformImage? {
        let bucket = Self.bucket(maxPixelSize)
        let key = "\(url.absoluteString)#\(bucket)" as NSString

        if let hit = cache.object(forKey: key) {
            return hit
        }

        let keyStr = key as String
        if let existing = inFlight[keyStr] {
            return await existing.value
        }

        var fetchURL = url
        // History can request saved thumbnails even when fixture startup failed.
        if ProcessInfo.isTestRun {
            guard let server = ProcessInfo.fixtureURL(in: ProcessInfo.processInfo.arguments) else { return nil }
            if url.host == "i.ytimg.com" {
                fetchURL = server.appendingPathComponent("ytimg").appendingPathComponent(url.path)
            } else if url.host == "artwork.fixture.invalid" {
                fetchURL = server.appendingPathComponent(url.path)
            } else if url.scheme != server.scheme || url.host != server.host || url.port != server.port {
                return nil
            }
        }
        let task = Task.detached(priority: .userInitiated) { [session, fetchURL] () -> PlatformImage? in
            var req = URLRequest(url: fetchURL, cachePolicy: .returnCacheDataElseLoad, timeoutInterval: 15)
            req.setValue(ImagePipeline.userAgent, forHTTPHeaderField: "User-Agent")
            ProfileTrace.tag(&req)
            guard let (data, resp) = try? await session.data(for: req, delegate: ProfileTrace.taskDelegate),
                  let http = resp as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode) else {
                return nil
            }
            guard ProfileTrace.isEnabled else {
                return Self.downsample(data: data, maxPixelSize: CGFloat(bucket))
            }
            let decodeStart = CACurrentMediaTime()
            let image = Self.downsample(data: data, maxPixelSize: CGFloat(bucket))
            ProfileTrace.event("decode", ["ms": Int((CACurrentMediaTime() - decodeStart) * 1000)])
            return image
        }

        inFlight[keyStr] = task
        let img = await task.value
        inFlight[keyStr] = nil

        if let img {
            let cost = img.cacheCost
            cache.setObject(img, forKey: key, cost: cost)
        }
        return img
    }

    private static let userAgent = "YouTubeTV/0.1 (Apple TV; tvOS)"

    public func prefetch(urls: [URL], maxPixelSize: CGFloat) {
        for url in urls.prefix(48) {
            Task { _ = await image(for: url, maxPixelSize: maxPixelSize) }
        }
    }

    public func clearAll() {
        cache.removeAllObjects()
        session.configuration.urlCache?.removeAllCachedResponses()
    }

    private nonisolated static func downsample(data: Data, maxPixelSize: CGFloat) -> PlatformImage? {
        let sourceOpts: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOpts as CFDictionary) else {
            return PlatformImage(data: data)
        }
        let thumbOpts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(64, Int(maxPixelSize)),
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOpts as CFDictionary) else {
            return PlatformImage(data: data)
        }
        return PlatformImage(cgImage: cgImage)
    }
}

public struct CachedArtworkView<Placeholder: View>: View {
    public let urlString: String?
    public let maxPixelSize: CGFloat
    public let contentMode: ContentMode
    @ViewBuilder public let placeholder: () -> Placeholder

    @State private var loaded: (urlString: String, image: PlatformImage)?

    public init(
        urlString: String?,
        maxPixelSize: CGFloat = 900,
        contentMode: ContentMode = .fill,
        @ViewBuilder placeholder: @escaping () -> Placeholder
    ) {
        self.urlString = urlString
        self.maxPixelSize = maxPixelSize
        self.contentMode = contentMode
        self.placeholder = placeholder
    }

    private var image: PlatformImage? {
        guard let urlString else { return nil }
        if let loaded, loaded.urlString == urlString { return loaded.image }
        return URL(string: urlString).flatMap { ImagePipeline.shared.cachedImage(for: $0, maxPixelSize: maxPixelSize) }
    }

    public var body: some View {
        ZStack {
            if let image {
                Image(platformImage: image)
                    .resizable()
                    .aspectRatio(contentMode: contentMode)
            } else {
                placeholder()
            }
        }
        .task(id: urlString) {
            guard let urlString, let url = URL(string: urlString), loaded?.urlString != urlString else { return }
            // Profiling only: whether the card shows a placeholder while it waits, and for how long.
            let waitStart = ProfileTrace.isEnabled
                && ImagePipeline.shared.cachedImage(for: url, maxPixelSize: maxPixelSize) == nil
                ? CACurrentMediaTime() : nil
            if let fetched = await ImagePipeline.shared.image(for: url, maxPixelSize: maxPixelSize) {
                loaded = (urlString, fetched)
                if let waitStart {
                    ProfileTrace.event("art", ["ms": Int((CACurrentMediaTime() - waitStart) * 1000), "name": url.path])
                }
            }
        }
    }
}
