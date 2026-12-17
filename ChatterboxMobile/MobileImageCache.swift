import CryptoKit
import ImageIO
import UIKit

/// Caps simultaneous image downloads/decodes on the phone so scrolling an image-heavy chat
/// doesn't flood network connections, CPU, or RAM.
actor MobileImageGate {
    static let shared = MobileImageGate(limit: 6)
    private let limit: Int
    private var active = 0
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []

    init(limit: Int) { self.limit = max(1, limit) }

    func acquire() async throws {
        if Task.isCancelled { throw CancellationError() }
        if active < limit {
            active += 1
            return
        }
        let token = UUID()
        let ok = await withTaskCancellationHandler {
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
        if !ok || Task.isCancelled { throw CancellationError() }
    }

    private func cancelWaiter(_ token: UUID) {
        guard let idx = waiters.firstIndex(where: { $0.id == token }) else { return }
        let waiter = waiters.remove(at: idx)
        waiter.continuation.resume(returning: false)
    }

    func release() {
        while !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.continuation.resume(returning: true)
            return
        }
        active = max(0, active - 1)
    }
}

/// Images from the Mac, kept on this phone: in memory while the app runs, and on disk in
/// Caches (which iOS may clear when space is short), so an image seen once shows at once
/// afterwards, after relaunching too, and while the Mac can't be reached. Keyed by chat, file,
/// its revision and the size asked for, so a changed file or a bigger copy is fetched anew.
/// All disk reads/writes and image decoding run off the main thread.
@MainActor
final class MobileImageCache {
    static let shared = MobileImageCache()
    /// Shared across all paired Macs so total decoded image RAM stays capped at 96 MB
    /// instead of N × 96 MB, with per-host key prefixing.
    private static let sharedMemory: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.totalCostLimit = 96 * 1024 * 1024
        return cache
    }()
    private let memory: NSCache<NSString, UIImage>
    private let memoryPrefix: String
    private let folder: URL
    /// Disk use is kept under this; the least recently used images go first.
    nonisolated static let diskLimit: Int64 = 400 * 1024 * 1024

    init(folder: URL = MobileSharedMedia.imageCacheFolder, hostID: UUID? = nil) {
        self.folder = folder
        self.memory = Self.sharedMemory
        self.memoryPrefix = hostID.map { "\($0.uuidString)|" } ?? ""
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        Task.detached(priority: .background) { [folder] in Self.prune(folder) }
    }

    /// "thumb" for list pictures, a pixel size for the chat, "full" for the original.
    static func key(chat: UUID, file: Companion.File, size: String) -> String {
        MobileSharedMedia.imageCacheKey(chat: chat, fileID: file.id, revision: file.revision, size: size)
    }

    /// True when the raw file for `key` is already cached on disk (including pre-cached by
    /// in-app prefetch or the Notification Service Extension).
    func hasOnDisk(_ key: String) -> Bool {
        FileManager.default.fileExists(atPath: Self.path(for: key, in: folder).path)
    }

    /// Writes raw prefetched bytes directly to disk without inflating bitmaps in RAM until shown.
    func storeRaw(_ data: Data, as key: String) {
        guard !data.isEmpty else { return }
        let url = Self.path(for: key, in: folder)
        Task.detached(priority: .utility) {
            try? data.write(to: url, options: .atomic)
        }
    }

    private func memoryKey(for key: String, maxPixels: Int?) -> String {
        let sized = maxPixels.map { "\(key)|fit:\($0)" } ?? key
        return memoryPrefix.isEmpty ? sized : memoryPrefix + sized
    }

    /// Fast, non-blocking RAM cache check (never touches disk).
    func memoryImage(_ key: String, maxPixels: Int? = nil) -> UIImage? {
        memory.object(forKey: memoryKey(for: key, maxPixels: maxPixels) as NSString)
    }

    /// Reads from RAM, or decodes from the on-disk cache off the main thread.
    /// When `maxPixels` is given, downsamples directly via ImageIO so a cached original never
    /// inflates to full resolution just for an inline display slot.
    func loadImage(_ key: String, maxPixels: Int? = nil) async -> UIImage? {
        let memKey = memoryKey(for: key, maxPixels: maxPixels)
        if let image = memory.object(forKey: memKey as NSString) { return image }
        let url = Self.path(for: key, in: folder)
        let decoded = await Task.detached(priority: .userInitiated) { () -> UIImage? in
            guard let data = try? Data(contentsOf: url) else { return nil }
            // Touch it off the main thread so pruning keeps what's in use.
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
            return Self.decode(data, maxPixels: maxPixels)
        }.value
        guard let decoded else { return nil }
        remember(decoded, memKey)
        return decoded
    }

    /// Decodes and writes `data` to the on-disk cache off the main thread, then stores in RAM.
    func store(_ data: Data, as key: String, maxPixels: Int? = nil) async -> UIImage? {
        let url = Self.path(for: key, in: folder)
        let decoded = await Task.detached(priority: .utility) { () -> UIImage? in
            guard let image = Self.decode(data, maxPixels: maxPixels) else { return nil }
            try? data.write(to: url, options: .atomic)
            return image
        }.value
        guard let decoded else { return nil }
        let memKey = memoryKey(for: key, maxPixels: maxPixels)
        remember(decoded, memKey)
        return decoded
    }

    func clear() {
        memory.removeAllObjects()
        let dir = folder
        Task.detached(priority: .utility) {
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }

    private func remember(_ image: UIImage, _ key: String) {
        let pixels = Int(image.size.width * image.scale * image.size.height * image.scale)
        memory.setObject(image, forKey: key as NSString, cost: max(pixels * 4, 1))
    }

    nonisolated private static func path(for key: String, in folder: URL) -> URL {
        MobileSharedMedia.imageCacheFileURL(for: key, in: folder)
    }

    nonisolated private static func decode(_ data: Data, maxPixels: Int?) -> UIImage? {
        if let maxPixels,
           let source = CGImageSourceCreateWithData(data as CFData, nil),
           let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, [
               kCGImageSourceCreateThumbnailFromImageAlways: true,
               kCGImageSourceCreateThumbnailWithTransform: true,
               kCGImageSourceThumbnailMaxPixelSize: maxPixels,
           ] as CFDictionary) {
            let image = UIImage(cgImage: cg)
            return image.preparingForDisplay() ?? image
        }
        guard let image = UIImage(data: data) else { return nil }
        return image.preparingForDisplay() ?? image
    }

    /// Drops the least recently used images once the folder is over the limit.
    nonisolated static func prune(_ folder: URL, limit: Int64 = diskLimit) {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
        guard let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys) else { return }
        var entries = files.compactMap { url -> (URL, Date, Int64)? in
            guard let values = try? url.resourceValues(forKeys: Set(keys)) else { return nil }
            return (url, values.contentModificationDate ?? .distantPast, Int64(values.fileSize ?? 0))
        }
        var total = entries.reduce(Int64(0)) { $0 + $1.2 }
        guard total > limit else { return }
        entries.sort { $0.1 < $1.1 }
        for (url, _, size) in entries where total > limit {
            try? FileManager.default.removeItem(at: url)
            total -= size
        }
    }
}
