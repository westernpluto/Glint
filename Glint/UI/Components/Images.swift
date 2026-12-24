import ImageIO
import SwiftUI

/// Thumbnail/artwork loader: memory cache + request coalescing + off-main downsampled decoding.
/// Raw bytes are also cached on disk by URLCache.
final class ImagePipeline: @unchecked Sendable {
    static let shared = ImagePipeline()
    /// Big enough for full-width cards and Now Playing artwork on 3× displays.
    static let maxPixelSize: CGFloat = 1280

    private let cache = NSCache<NSURL, UIImage>()
    private let lock = NSLock()
    private var inflight: [URL: Task<UIImage?, Never>] = [:]

    private init() {
        cache.totalCostLimit = 150 << 20
        cache.countLimit = 600
    }

    func cached(_ url: URL) -> UIImage? { cache.object(forKey: url as NSURL) }

    /// Images only (thumbnails come in bursts while scrolling): their own connections, and a
    /// request that hangs gives up soon so it can be retried.
    private static let session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 15
        cfg.httpMaximumConnectionsPerHost = 8
        cfg.requestCachePolicy = .returnCacheDataElseLoad
        cfg.urlCache = URLCache(memoryCapacity: 16 << 20, diskCapacity: 200 << 20)
        return URLSession(configuration: cfg)
    }()

    func image(_ url: URL) async -> UIImage? {
        if let hit = cached(url) { return hit }
        let task: Task<UIImage?, Never> = lock.withLock {
            if let running = inflight[url] { return running }
            let t = Task.detached(priority: .utility) { await ImagePipeline.fetch(url) }
            inflight[url] = t
            return t
        }
        let image = await task.value
        lock.withLock { if inflight[url] == task { inflight[url] = nil } }
        if let image, let cg = image.cgImage {
            cache.setObject(image, forKey: url as NSURL, cost: cg.bytesPerRow * cg.height)
        }
        return image
    }

    private enum Outcome { case image(UIImage), missing, failed }

    /// Up to three tries for network trouble or a busy server (not for a size that doesn't
    /// exist); a YouTube thumbnail that's missing in this size falls back to the standard one.
    private static func fetch(_ url: URL) async -> UIImage? {
        for attempt in 0..<3 {
            switch await load(url) {
            case .image(let img): return img
            case .missing:
                for alt in alternatives(url) {
                    if case .image(let img) = await load(alt) { return img }
                }
                return nil
            case .failed:
                if attempt < 2 { try? await Task.sleep(nanoseconds: attempt == 0 ? 400_000_000 : 1_200_000_000) }
            }
        }
        return nil
    }

    private static func load(_ url: URL) async -> Outcome {
        guard let (data, resp) = try? await session.data(from: url) else { return .failed }
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 200
        if code == 404 || code == 410 { return .missing }
        guard (200..<300).contains(code) else { return .failed }
        guard let img = decode(data) else { return .failed }
        return .image(img)
    }

    /// Other sizes of the same YouTube thumbnail (hq720 / maxres / custom ones aren't always there).
    private static func alternatives(_ url: URL) -> [URL] {
        let s = url.absoluteString
        guard url.host?.contains("ytimg.com") == true,
              let r = s.range(of: "/vi(_webp)?/[^/]+/", options: .regularExpression) else { return [] }
        let base = s[..<r.upperBound].replacingOccurrences(of: "/vi_webp/", with: "/vi/")
        return ["hqdefault.jpg", "mqdefault.jpg"].compactMap { name in
            s.hasSuffix(name) ? nil : URL(string: base + name)
        }
    }

    private static func decode(_ data: Data) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,      // decode now, not on the main thread at draw time
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return UIImage(data: data) }
        return UIImage(cgImage: cg)
    }
}

struct RemoteImage: View {
    var url: URL?
    var contentMode: ContentMode = .fill
    /// Shown instead when `url` can't be loaded (e.g. a hi-res size that doesn't exist).
    var fallback: URL? = nil
    @State private var loaded: UIImage?
    @State private var loadedURL: URL?

    var body: some View {
        // Cache hits render synchronously, so scrolling back never flashes a placeholder.
        let image = (loadedURL == url ? loaded : nil) ?? url.flatMap { ImagePipeline.shared.cached($0) }
            ?? fallback.flatMap { ImagePipeline.shared.cached($0) }
        ZStack {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: contentMode)
                    .transition(.opacity)
            } else {
                Rectangle().fill(.quaternary)
            }
        }
        .animation(.easeOut(duration: 0.2), value: image != nil)
        .task(id: url) {
            guard let url, ImagePipeline.shared.cached(url) == nil else { return }
            // Still blank after the pipeline's own retries (offline for a moment): try again
            // while the card stays on screen instead of leaving it empty.
            for pause in [UInt64(0), 4, 10] {
                if pause > 0 { try? await Task.sleep(nanoseconds: pause * 1_000_000_000) }
                guard !Task.isCancelled else { return }
                var img = await ImagePipeline.shared.image(url)
                if img == nil, let fallback { img = await ImagePipeline.shared.image(fallback) }
                guard !Task.isCancelled else { return }
                if let img {
                    loaded = img
                    loadedURL = url
                    return
                }
            }
        }
    }
}

struct Avatar: View {
    var url: URL?
    var size: CGFloat
    var placeholder = "person.circle.fill"

    var body: some View {
        Group {
            if let url {
                RemoteImage(url: url)
            } else {
                Image(systemName: placeholder)
                    .resizable()
                    .scaledToFit()
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
    }
}

/// 16:9 thumbnail with duration / live badge.
struct Thumbnail: View {
    var url: URL?
    var duration: String?
    var isLive = false
    var corner: CGFloat = Metrics.corner
    /// When set, shows how much of this video you've already watched.
    var videoId: String? = nil
    /// YouTube's own progress for it (signed in), 0–100, from the feed this card came from.
    var watchedPercent: Double? = nil

    var body: some View {
        // Signed in, the account's progress (what YouTube sent with the card, else the latest
        // known for the video); signed out, what was watched on this iPhone.
        let fromCard = AccountStore.shared.isSignedIn ? watchedPercent.map { min(max($0 / 100, 0), 1) } : nil
        let watched = fromCard.flatMap { $0 > 0 ? $0 : nil } ?? videoId.flatMap { WatchHistory.shared.progress(for: $0) }
        Color.clear
            .aspectRatio(16 / 9, contentMode: .fit)
            .overlay { RemoteImage(url: url) }
            .overlay(alignment: .bottomTrailing) {
                if isLive {
                    Badge(text: "LIVE", tint: .red)
                        .padding(.bottom, watched == nil ? 0 : 4)
                } else if let duration, !duration.isEmpty {
                    Badge(text: duration)
                        .padding(.bottom, watched == nil ? 0 : 4)
                }
            }
            .overlay(alignment: .bottom) {
                if let watched {
                    GeometryReader { g in
                        ZStack(alignment: .leading) {
                            Rectangle().fill(.white.opacity(0.35))
                            Rectangle().fill(Color.accentColor).frame(width: g.size.width * watched)
                        }
                    }
                    .frame(height: 4)
                    .accessibilityLabel("\(Int(watched * 100))% watched")
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
    }
}

struct Badge: View {
    var text: String
    var tint: Color = .black.opacity(0.75)

    var body: some View {
        Text(text)
            .font(.caption2.weight(.semibold).monospacedDigit())
            .foregroundStyle(.white)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(tint, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            .padding(6)
    }
}

extension Color {
    static let cardFill = Color(uiColor: .secondarySystemBackground)
}
