import AppKit
import CryptoKit
import ImageIO
import UniformTypeIdentifiers

/// Limits simultaneous image decodes so opening an image-heavy chat doesn't flood CPU and RAM.
actor ImageDecodeGate {
    static let shared = ImageDecodeGate(limit: 4)
    private let limit: Int
    private var active = 0
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []

    init(limit: Int) { self.limit = max(1, limit) }

    /// Runs `work` once a slot is available, returning `nil` if cancelled while waiting.
    func run<T: Sendable>(_ work: @escaping @Sendable () -> T?) async -> T? {
        guard await acquire() else { return nil }
        defer { release() }
        guard !Task.isCancelled else { return nil }
        return await Task.detached(priority: .userInitiated, operation: work).value
    }

    private func acquire() async -> Bool {
        if Task.isCancelled { return false }
        if active < limit {
            active += 1
            return true
        }
        let token = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: false)
                } else {
                    waiters.append((token, continuation))
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(token) }
        }
    }

    private func cancelWaiter(_ token: UUID) {
        guard let idx = waiters.firstIndex(where: { $0.id == token }) else { return }
        let waiter = waiters.remove(at: idx)
        waiter.continuation.resume(returning: false)
    }

    private func release() {
        while !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.continuation.resume(returning: true)
            return
        }
        active = max(0, active - 1)
    }
}

/// Pictures in the transcript, read once and off the main thread. Sizes come from the file's
/// metadata (no decode), so a placeholder can hold the final shape; thumbnails are made at
/// the size they're drawn and kept in RAM and on disk, so switching back or relaunching
/// doesn't decode multi-megabyte PNGs again.
enum TranscriptImages {
    private final class Box: NSObject {
        let size: CGSize
        init(_ size: CGSize) { self.size = size }
    }

    /// Cached resolved media/images/made-files for an assistant reply so SwiftUI redraws
    /// don't re-run path regexes and FileManager.fileExists on the main thread every frame.
    struct ResolvedReplyMedia: Sendable {
        let referencedMedia: [URL]
        let referencedImages: [URL]
        let madeImages: [URL]
        let madeMedia: [URL]
        let madeDocuments: [URL]
    }

    private final class ReplyMediaBox: NSObject {
        let value: ResolvedReplyMedia
        let cachedAt: Date
        init(_ value: ResolvedReplyMedia, cachedAt: Date = Date()) {
            self.value = value
            self.cachedAt = cachedAt
        }
    }

    nonisolated(unsafe) private static let sizes: NSCache<NSString, Box> = {
        let cache = NSCache<NSString, Box>()
        cache.countLimit = 2000
        return cache
    }()
    nonisolated(unsafe) private static let thumbnails: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.totalCostLimit = 256 * 1024 * 1024
        return cache
    }()
    nonisolated(unsafe) private static let animated: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.totalCostLimit = 128 * 1024 * 1024
        return cache
    }()
    nonisolated(unsafe) private static let replyMedia: NSCache<NSString, ReplyMediaBox> = {
        let cache = NSCache<NSString, ReplyMediaBox>()
        cache.countLimit = 500
        return cache
    }()

    /// On-disk thumbnail cache, pruned LRU to keep disk usage bounded.
    private static let diskLimit: Int64 = 250 * 1024 * 1024
    private static let diskFolder: URL = {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let folder = base.appendingPathComponent("Chatterbox/Thumbnails", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        Task.detached(priority: .background) { pruneDiskCache(folder) }
        return folder
    }()

    /// Resolved media/images/made-files for a final assistant reply, cached briefly in RAM so
    /// scrolling, streaming, and typing don't repeatedly hit FileManager on the main thread.
    static func resolvedReplyMedia(for item: DisplayItem, folder: String?) -> ResolvedReplyMedia {
        let madeKey = item.made.map { "\($0.count)|\($0.last ?? "")" } ?? ""
        let key = "\(item.id.uuidString)|\(item.text.count)|\(item.text.hashValue)|\(folder ?? "")|\(madeKey)" as NSString
        if let hit = replyMedia.object(forKey: key), Date().timeIntervalSince(hit.cachedAt) < 5 {
            return hit.value
        }
        let media = ChatSession.referencedMedia(in: item.text, folder: folder)
        let images = ChatSession.referencedImages(in: item.text, folder: folder)
        let made = ChatSession.madeFiles(item, folder: folder)
        let resolved = ResolvedReplyMedia(
            referencedMedia: media,
            referencedImages: images,
            madeImages: made.images,
            madeMedia: made.media,
            madeDocuments: made.documents
        )
        replyMedia.setObject(ReplyMediaBox(resolved), forKey: key)
        return resolved
    }

    /// The image's size in points as NSImage would report it (pixels at its DPI), from its
    /// metadata alone. Cached.
    static func size(of url: URL) -> CGSize? {
        let key = url.path as NSString
        if let box = sizes.object(forKey: key) { return box.size }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              var width = properties[kCGImagePropertyPixelWidth] as? Double,
              var height = properties[kCGImagePropertyPixelHeight] as? Double else { return nil }
        // Rotated photos report their stored size; show them as they're meant to stand.
        if let orientation = properties[kCGImagePropertyOrientation] as? Int, (5...8).contains(orientation) { swap(&width, &height) }
        let dpi = (properties[kCGImagePropertyDPIWidth] as? Double).flatMap { $0 > 0 ? $0 : nil } ?? 72
        let size = CGSize(width: width * 72 / dpi, height: height * 72 / dpi)
        sizes.setObject(Box(size), forKey: key)
        return size
    }

    /// The size, looked up off the main thread the first time.
    static func loadSize(of url: URL) async -> CGSize? {
        if let box = sizes.object(forKey: url.path as NSString) { return box.size }
        return await Task.detached(priority: .userInitiated) { size(of: url) }.value
    }

    /// A thumbnail no bigger than `maxPixels` on its long side, at `pointsPerPixel` (1 for
    /// photos drawn at their pixel size, 0.5 for retina screenshots). Cached.
    static func cachedThumbnail(_ url: URL, maxPixels: Int) -> NSImage? {
        thumbnails.object(forKey: "\(maxPixels)|\(url.path)" as NSString)
    }

    static func thumbnail(_ url: URL, maxPixels: Int, pointsPerPixel: Double = 1) async -> NSImage? {
        let key = "\(maxPixels)|\(url.path)" as NSString
        if let hit = thumbnails.object(forKey: key) { return hit }
        let folder = diskFolder
        let made = await ImageDecodeGate.shared.run { () -> (CGImage, Int)? in
            let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            let mtime = Int64(values?.contentModificationDate?.timeIntervalSince1970 ?? 0)
            let fileSize = values?.fileSize ?? 0
            let diskKey = "\(maxPixels)|\(url.path)|\(mtime)|\(fileSize)"
            let hash = SHA256.hash(data: Data(diskKey.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
            let jpgURL = folder.appendingPathComponent(hash + ".jpg")
            let pngURL = folder.appendingPathComponent(hash + ".png")

            // Fast path: load already-downsized thumbnail from disk cache.
            for cachedURL in [jpgURL, pngURL] {
                if FileManager.default.fileExists(atPath: cachedURL.path),
                   let src = CGImageSourceCreateWithURL(cachedURL as CFURL, nil),
                   let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) {
                    try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: cachedURL.path)
                    return (cg, cg.bytesPerRow * cg.height)
                }
            }

            // Slow path: decode downsized thumbnail from source file and save to disk cache.
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                                                          kCGImageSourceThumbnailMaxPixelSize: maxPixels,
                                                                          kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary)
            else { return nil }

            let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
            let hasAlpha = props?[kCGImagePropertyHasAlpha] as? Bool ?? false
            let targetURL = hasAlpha ? pngURL : jpgURL
            let uti = (hasAlpha ? UTType.png : UTType.jpeg).identifier as CFString
            let data = NSMutableData()
            if let dest = CGImageDestinationCreateWithData(data, uti, 1, nil) {
                CGImageDestinationAddImage(dest, cg, hasAlpha ? nil : [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
                if CGImageDestinationFinalize(dest) {
                    try? (data as Data).write(to: targetURL, options: .atomic)
                }
            }
            return (cg, cg.bytesPerRow * cg.height)
        }
        guard let (cg, cost) = made else { return nil }
        let image = NSImage(cgImage: cg, size: NSSize(width: Double(cg.width) * pointsPerPixel, height: Double(cg.height) * pointsPerPixel))
        thumbnails.setObject(image, forKey: key, cost: cost)
        return image
    }

    private static func pruneDiskCache(_ folder: URL) {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
        guard let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys) else { return }
        var entries = files.compactMap { url -> (URL, Date, Int64)? in
            guard let values = try? url.resourceValues(forKeys: Set(keys)) else { return nil }
            return (url, values.contentModificationDate ?? .distantPast, Int64(values.fileSize ?? 0))
        }
        var total = entries.reduce(Int64(0)) { $0 + $1.2 }
        guard total > diskLimit else { return }
        entries.sort { $0.1 < $1.1 }
        for (url, _, size) in entries where total > diskLimit {
            try? FileManager.default.removeItem(at: url)
            total -= size
        }
    }

    /// An animated image (a GIF), its bytes read off the main thread once. Frames decode as it plays.
    static func cachedAnimated(_ url: URL) -> NSImage? { animated.object(forKey: url.path as NSString) }

    static func animatedImage(_ url: URL) async -> NSImage? {
        let key = url.path as NSString
        if let hit = animated.object(forKey: key) { return hit }
        guard let data = await Task.detached(priority: .userInitiated, operation: { try? Data(contentsOf: url) }).value,
              let image = NSImage(data: data) else { return nil }
        animated.setObject(image, forKey: key, cost: data.count)
        return image
    }
}
