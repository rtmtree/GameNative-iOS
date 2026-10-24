import SwiftUI
import UIKit

/// Loads and caches store art. `AsyncImage` keeps nothing between cells, so a
/// scrolled grid fetches every cover again; this keeps decoded images in
/// memory and the bytes in `URLCache`.
final class ImageLoader {
    static let shared = ImageLoader()

    private let memory = NSCache<NSURL, UIImage>()
    private let session: URLSession
    private var failed: Set<URL> = []

    private init() {
        memory.countLimit = 400
        let configuration = URLSessionConfiguration.default
        configuration.urlCache = URLCache(memoryCapacity: 32 << 20, diskCapacity: 512 << 20)
        configuration.requestCachePolicy = .returnCacheDataElseLoad
        session = URLSession(configuration: configuration)
    }

    func cached(_ url: URL) -> UIImage? { memory.object(forKey: url as NSURL) }

    /// "Clear Image Cache".
    func clear() {
        memory.removeAllObjects()
        failed.removeAll()
        session.configuration.urlCache?.removeAllCachedResponses()
    }

    func hasFailed(_ url: URL) -> Bool { failed.contains(url) }

    func load(_ url: URL, maxPixel: CGFloat = 900) async -> UIImage? {
        if let hit = cached(url) { return hit }
        if failed.contains(url) { return nil }
        let data: Data
        if url.isFileURL {
            // Custom games' covers are files in their folders.
            guard let local = try? Data(contentsOf: url) else {
                failed.insert(url)
                return nil
            }
            data = local
        } else {
            guard let (remote, response) = try? await session.data(from: url),
                  (response as? HTTPURLResponse)?.statusCode == 200 else {
                failed.insert(url)
                return nil
            }
            data = remote
        }
        let image = await Task.detached(priority: .utility) {
            Self.decode(data, maxPixel: maxPixel)
        }.value
        if let image { memory.setObject(image, forKey: url as NSURL) } else { failed.insert(url) }
        return image
    }

    /// Decoded at display size: a 600×900 capsule is 2 MB decoded, and a grid
    /// holds a few dozen of them.
    private nonisolated static func decode(_ data: Data, maxPixel: CGFloat) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: cg)
    }
}

/// `CoilImage`/`ListItemImage`: an image from the first URL that loads, with
/// a fallback chain like GameNative's header → hero.
struct RemoteImage<Placeholder: View>: View {
    let urls: [URL]
    var contentMode: ContentMode = .fill
    var maxPixel: CGFloat = 900
    var onResult: ((Bool) -> Void)?
    @ViewBuilder var placeholder: () -> Placeholder

    @State private var image: UIImage?
    @State private var resolved = false

    init(_ urls: [URL?], contentMode: ContentMode = .fill, maxPixel: CGFloat = 900,
         onResult: ((Bool) -> Void)? = nil,
         @ViewBuilder placeholder: @escaping () -> Placeholder) {
        self.urls = urls.compactMap { $0 }
        self.contentMode = contentMode
        self.maxPixel = maxPixel
        self.onResult = onResult
        self.placeholder = placeholder
        let hit = self.urls.lazy.compactMap { ImageLoader.shared.cached($0) }.first
        _image = State(initialValue: hit)
        _resolved = State(initialValue: hit != nil)
    }

    var body: some View {
        ZStack {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: contentMode)
            } else {
                placeholder()
            }
        }
        .task(id: urls) {
            if image != nil {
                onResult?(true)
                return
            }
            for url in urls {
                if let loaded = await ImageLoader.shared.load(url, maxPixel: maxPixel) {
                    image = loaded
                    resolved = true
                    onResult?(true)
                    return
                }
            }
            resolved = true
            onResult?(false)
        }
    }
}

extension RemoteImage where Placeholder == Color {
    init(_ urls: [URL?], contentMode: ContentMode = .fill, maxPixel: CGFloat = 900,
         onResult: ((Bool) -> Void)? = nil) {
        self.init(urls, contentMode: contentMode, maxPixel: maxPixel, onResult: onResult) { Color.clear }
    }
}
