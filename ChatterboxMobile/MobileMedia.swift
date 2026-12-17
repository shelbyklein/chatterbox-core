import AVKit
import CryptoKit
import ImageIO
import SceneKit
import SwiftUI
import UIKit

/// Downloaded animations, videos and models kept in shared Caches so revisiting a chat,
/// scrolling back, or opening after a rich push plays immediately without re-fetching.
@MainActor
final class MobileMediaCache {
    static let shared = MobileMediaCache()
    private let folder: URL
    nonisolated static let diskLimit: Int64 = 200 * 1024 * 1024
    nonisolated static let maxEntryBytes = 50 * 1024 * 1024

    init(folder: URL = MobileSharedMedia.mediaCacheFolder) {
        self.folder = folder
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        Task.detached(priority: .background) { [folder] in Self.prune(folder) }
    }

    func hasOnDisk(_ key: String) -> Bool {
        FileManager.default.fileExists(atPath: Self.path(for: key, in: folder).path)
    }

    func touch(_ key: String) {
        let url = Self.path(for: key, in: folder)
        Task.detached(priority: .utility) {
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        }
    }

    /// Returns an already-materialized playback copy in `tmp/` without reading the video into RAM.
    func existingVideoURL(for key: String, ext: String) -> URL? {
        let url = Self.temporaryVideoURL(for: key, ext: ext)
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey]),
              let size = values.fileSize, size > 0 else { return nil }
        touch(key)
        return url
    }

    /// Clones a cached video from `Library/Caches/Media` into `tmp/<hash>.<ext>` via APFS copy-on-write
    /// so `AVPlayer` gets a file with its extension without buffering megabytes in memory.
    func materializeVideo(for key: String, ext: String) async -> URL? {
        if let existing = existingVideoURL(for: key, ext: ext) { return existing }
        let source = Self.path(for: key, in: folder)
        let dest = Self.temporaryVideoURL(for: key, ext: ext)
        return await Task.detached(priority: .userInitiated) { () -> URL? in
            let fm = FileManager.default
            guard let values = try? source.resourceValues(forKeys: [.fileSizeKey]),
                  let size = values.fileSize, size > 0 else { return nil }
            try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: source.path)
            if let existingSize = (try? dest.resourceValues(forKeys: [.fileSizeKey]).fileSize), existingSize > 0 {
                return dest
            }
            let staging = dest.deletingLastPathComponent()
                .appendingPathComponent(".\(dest.lastPathComponent)-\(UUID().uuidString).tmp")
            defer { try? fm.removeItem(at: staging) }
            do {
                try fm.copyItem(at: source, to: staging)
                if fm.fileExists(atPath: dest.path) {
                    _ = try fm.replaceItemAt(dest, withItemAt: staging)
                } else {
                    try fm.moveItem(at: staging, to: dest)
                }
                return dest
            } catch {
                if let existingSize = (try? dest.resourceValues(forKeys: [.fileSizeKey]).fileSize), existingSize > 0 {
                    return dest
                }
                return nil
            }
        }.value
    }

    nonisolated static func temporaryVideoURL(for key: String, ext: String) -> URL {
        let cleaned = ext.isEmpty ? "mp4" : ext
        return FileManager.default.temporaryDirectory.appendingPathComponent(fileName(for: key) + "." + cleaned)
    }

    func load(_ key: String) async -> Data? {
        let url = Self.path(for: key, in: folder)
        return await Task.detached(priority: .userInitiated) { () -> Data? in
            guard let data = try? Data(contentsOf: url), !data.isEmpty else { return nil }
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
            return data
        }.value
    }

    func store(_ data: Data, as key: String) {
        guard !data.isEmpty, data.count <= Self.maxEntryBytes else { return }
        let url = Self.path(for: key, in: folder)
        Task.detached(priority: .utility) {
            try? data.write(to: url, options: .atomic)
        }
    }

    nonisolated static func fileName(for key: String) -> String {
        MobileSharedMedia.fileName(for: key)
    }

    nonisolated private static func path(for key: String, in folder: URL) -> URL {
        MobileSharedMedia.mediaCacheFileURL(for: key, in: folder)
    }

    nonisolated private static func prune(_ folder: URL) {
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
}

/// A GIF, video, Lottie animation or 3D model from the chat, fetched from the Mac and playing
/// (a model turns: drag to turn it, pinch to zoom).
struct RemoteMedia: View {
    let file: Companion.File
    let chat: UUID
    @Environment(MobileStore.self) private var store
    /// iOS's own word on whether the app is in front (same as RemoteImage).
    private var app: MobileAppState { .shared }
    @State private var loaded: Loaded?
    @State private var loadedKey: String?
    @State private var failed = false
    @State private var retry = 0
    @State private var visible = true
    @State private var gifAspect: CGFloat?
    /// Owned outside `.task` so `NavigationSplitView`'s transient compact-column transitions
    /// cannot cancel an in-flight cache read or download and leave the spinner stuck forever.
    @State private var loadTask: Task<Void, Never>?
    @State private var activeRequest: LoadRequest?
    @State private var loadToken = UUID()
    @Environment(\.colorScheme) private var scheme

    private struct LoadRequest: Hashable {
        let key: String
        let active: Bool
        let retry: Int
        let host: String?
    }

    enum Loaded {
        case gif(UIImage)
        case video(URL)
        case page(String)
        /// A 3D model's page (three.js), shown at a fixed height.
        case model(String)
        case scene(SCNScene)
    }

    static func isMedia(_ file: Companion.File) -> Bool {
        MediaKind.of(name: file.name, contents: { nil }) != nil || (file.name as NSString).pathExtension.lowercased() == "json"
    }

    private var mediaKey: String {
        store.scoped(MobileSharedMedia.mediaCacheKey(chat: chat, fileID: file.id, revision: file.revision))
    }

    private var loadRequest: LoadRequest {
        LoadRequest(key: mediaKey, active: app.isActive, retry: retry, host: store.connection?.hosts.first)
    }

    var body: some View {
        Group {
            switch loaded {
            case .gif(let image):
                AnimatedImageView(image: image, isPlaying: visible && app.isActive)
                    .aspectRatio(image.size.width / max(image.size.height, 1), contentMode: .fit)
                    .frame(maxWidth: 360)
                    .accessibilityElement(children: .ignore)
                    .accessibilityAddTraits(.isImage)
                    .accessibilityLabel(file.name)
                    .accessibilityIdentifier("chat-media-\(file.id.uuidString.lowercased())")
            case .video(let url):
                LoopingVideo(url: url, fileID: file.id, fileName: file.name, isVisible: visible && app.isActive).frame(maxWidth: 520)
            case .page(let html):
                HTMLPreview(source: .html(html), maxHeight: 480)
            case .model(let html):
                HTMLPreview(source: .html(html), maxHeight: 360).frame(height: 360)
            case .scene(let scene):
                SceneView(scene: scene, options: [.allowsCameraControl, .autoenablesDefaultLighting]).frame(height: 360)
            case nil:
                Group {
                    if let aspect = gifAspect {
                        RoundedRectangle(cornerRadius: 10).fill(Color(uiColor: .secondarySystemBackground))
                            .aspectRatio(aspect, contentMode: .fit)
                            .frame(maxWidth: 360)
                    } else {
                        RoundedRectangle(cornerRadius: 10).fill(Color(uiColor: .secondarySystemBackground))
                            .frame(height: 160)
                    }
                }
                .overlay {
                    if failed {
                        Button("Couldn't load \(file.name). Tap to retry.") {
                            failed = false
                            retry += 1
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(8)
                        .accessibilityIdentifier("retry-media-\(file.id.uuidString.lowercased())")
                    } else if visible {
                        ProgressView()
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture {
                    guard !failed, loadTask == nil else { return }
                    activeRequest = nil
                    ensureLoad(for: loadRequest)
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .modifier(ImageVisibility(report: { now in
            guard visible != now else { return }
            visible = now
            if now {
                ensureLoad(for: loadRequest)
            } else {
                // Release decoded animated GIF frames offscreen while preserving measured height.
                if case .gif(let image) = loaded {
                    gifAspect = image.size.width / max(image.size.height, 1)
                    loaded = nil
                    activeRequest = nil
                }
            }
        }))
        .onAppear { ensureLoad(for: loadRequest) }
        .onChange(of: loadRequest, initial: true) { _, request in
            ensureLoad(for: request)
        }
        .onChange(of: app.isBackground) { _, background in
            if background {
                loadTask?.cancel()
                loadTask = nil
                if loaded == nil && !failed { activeRequest = nil }
            } else {
                ensureLoad(for: loadRequest)
            }
        }
    }

    private func existingCachedVideoURL(for key: String) -> URL? {
        guard MediaKind.of(name: file.name, contents: { nil }) == .video else { return nil }
        let ext = (file.name as NSString).pathExtension
        return MobileMediaCache.shared.existingVideoURL(for: key, ext: ext)
    }

    private func ensureLoad(for request: LoadRequest) {
        if loadedKey != request.key {
            loadTask?.cancel()
            loadTask = nil
            activeRequest = nil
            loaded = nil
            failed = false
            loadedKey = request.key
        }
        guard loaded == nil else { return }
        if let url = existingCachedVideoURL(for: request.key) {
            loadTask?.cancel()
            loadTask = nil
            activeRequest = nil
            loaded = .video(url)
            failed = false
            return
        }
        if loadTask != nil, activeRequest == request { return }
        if failed, activeRequest == request { return }
        loadTask?.cancel()
        activeRequest = request
        let token = UUID()
        loadToken = token
        loadTask = Task {
            await runLoad(for: request, token: token)
        }
    }

    private func runLoad(for request: LoadRequest, token: UUID) async {
        defer {
            if loadToken == token { loadTask = nil }
        }
        // Instant zero-copy playback for videos already in the shared disk cache.
        if MediaKind.of(name: file.name, contents: { nil }) == .video {
            let ext = (file.name as NSString).pathExtension
            if let url = await MobileMediaCache.shared.materializeVideo(for: request.key, ext: ext) {
                guard loadedKey == request.key else { return }
                loaded = .video(url)
                failed = false
                return
            }
        } else if let cached = await MobileMediaCache.shared.load(request.key) {
            // Match RemoteImage: never discard a completed disk-cache hit on cancellation.
            if let decoded = await decode(cached, key: request.key) {
                guard loadedKey == request.key else { return }
                loaded = decoded
                failed = false
                return
            }
        }
        guard !Task.isCancelled, loadToken == token, request.active else { return }
        failed = false
        for delay in [0.0, 0.75, 2.0] {
            do {
                if delay > 0 { try await Task.sleep(for: .seconds(delay)) }
                let data = try await store.file(file, in: chat)
                try Task.checkCancellation()
                guard loadToken == token, loadedKey == request.key else { return }
                guard let decoded = await decode(data, key: request.key) else {
                    failed = true
                    return
                }
                MobileMediaCache.shared.store(data, as: request.key)
                guard loadedKey == request.key else { return }
                loaded = decoded
                failed = false
                return
            } catch {
                // Task cancellation (host switch, backgrounding, key change) is ordinary,
                // not a broken file — keep the spinner so the next request loads it cleanly.
                if Task.isCancelled { return }
            }
        }
        guard !Task.isCancelled, loadToken == token, loadedKey == request.key else { return }
        failed = true
    }

    private func decode(_ data: Data, key: String) async -> Loaded? {
        let name = file.name
        let ext = (name as NSString).pathExtension
        let dark = scheme == .dark
        let cacheStem = MobileMediaCache.fileName(for: key)
        switch MediaKind.of(name: name, contents: { data }) {
        case .animatedImage:
            let image = await Task.detached(priority: .userInitiated) { Self.animatedImage(data) }.value
            return image.map { .gif($0) }
        case .video:
            // AVPlayer plays from a file: keep a copy in temporary storage.
            let url = MobileMediaCache.temporaryVideoURL(for: key, ext: ext)
            let ok = await Task.detached(priority: .userInitiated) { (try? data.write(to: url, options: .atomic)) != nil }.value
            return ok ? .video(url) : nil
        case .lottie:
            return .page(MediaKind.lottiePage(json: String(decoding: data, as: UTF8.self)))
        case .dotLottie:
            let html = await Task.detached(priority: .userInitiated) { MediaKind.dotLottiePage(base64: data.base64EncodedString()) }.value
            return .page(html)
        case .model3D:
            guard data.count <= MediaKind.modelPreviewLimit else { return nil }
            let html = await Task.detached(priority: .userInitiated) { MediaKind.modelPage(base64: data.base64EncodedString(), ext: ext, dark: dark) }.value
            return .model(html)
        case .usdz:
            // SceneKit reads a USDZ from a file.
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(cacheStem + ".usdz")
            let scene = await Task.detached(priority: .userInitiated) { () -> SCNScene? in
                guard (try? data.write(to: url, options: .atomic)) != nil else { return nil }
                return try? SCNScene(url: url)
            }.value
            return scene.map { .scene($0) }
        case nil:
            return nil
        }
    }

    /// A GIF's frames downsampled to display size with a bounded frame count so multi-hundred-frame
    /// GIFs cannot exhaust iOS memory while preserving accurate total animation timing.
    nonisolated static func animatedImage(_ data: Data) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return UIImage(data: data) }
        let count = CGImageSourceGetCount(source)
        guard count > 1 else {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 720,
            ]
            if let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
                return UIImage(cgImage: cg)
            }
            return UIImage(data: data)
        }
        let maxFrames = 60
        let step = max(1, (count + maxFrames - 1) / maxFrames)
        let maxPixelSize = count > 40 ? 480 : 720
        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        var frames: [UIImage] = []
        frames.reserveCapacity(min(count, maxFrames))
        var duration = 0.0
        for index in 0..<count {
            let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
            let gif = properties?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
            let delay = (gif?[kCGImagePropertyGIFUnclampedDelayTime] as? Double) ?? (gif?[kCGImagePropertyGIFDelayTime] as? Double) ?? 0.1
            duration += delay < 0.02 ? 0.1 : delay
            guard index % step == 0 else { continue }
            if let frame = CGImageSourceCreateThumbnailAtIndex(source, index, thumbOptions as CFDictionary)
                ?? CGImageSourceCreateImageAtIndex(source, index, nil) {
                frames.append(UIImage(cgImage: frame))
            }
        }
        guard !frames.isEmpty else { return UIImage(data: data) }
        return UIImage.animatedImage(with: frames, duration: max(duration, 0.1)) ?? frames.first
    }
}

/// UIImageView plays an animated UIImage; SwiftUI's Image shows only its first frame.
struct AnimatedImageView: UIViewRepresentable {
    let image: UIImage
    var isPlaying: Bool = true

    func makeUIView(context: Context) -> UIImageView {
        let view = UIImageView(image: image)
        view.contentMode = .scaleAspectFit
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        if isPlaying { view.startAnimating() }
        return view
    }

    func updateUIView(_ view: UIImageView, context: Context) {
        if view.image !== image {
            view.image = image
        }
        if isPlaying {
            if !view.isAnimating { view.startAnimating() }
        } else if view.isAnimating {
            view.stopAnimating()
        }
    }
}

/// A video that plays muted and loops, with the usual controls.
private struct LoopingVideo: View {
    let url: URL
    let fileID: UUID
    let fileName: String
    var isVisible: Bool = true
    @State private var player: AVQueuePlayer?
    @State private var looper: AVPlayerLooper?
    @State private var loadedURL: URL?
    @State private var aspect: CGFloat = 16 / 9
    @State private var aspectTask: Task<Void, Never>?

    var body: some View {
        VideoPlayer(player: player)
            .aspectRatio(aspect, contentMode: .fit)
            .accessibilityLabel(fileName)
            .accessibilityIdentifier("chat-media-\(fileID.uuidString.lowercased())")
            .onAppear { ensurePlayer() }
            .onChange(of: url) { _, _ in ensurePlayer() }
            .onChange(of: isVisible) { _, visible in
                if visible {
                    ensurePlayer()
                } else {
                    player?.pause()
                }
            }
            .onDisappear { player?.pause() }
    }

    private func ensurePlayer() {
        if loadedURL == url, let player {
            if isVisible { player.play() } else { player.pause() }
            return
        }
        aspectTask?.cancel()
        loadedURL = url
        let queue = AVQueuePlayer()
        queue.isMuted = true
        looper = AVPlayerLooper(player: queue, templateItem: AVPlayerItem(url: url))
        player = queue
        if isVisible { queue.play() }
        let target = url
        aspectTask = Task {
            if let track = try? await AVURLAsset(url: target).loadTracks(withMediaType: .video).first,
               let natural = try? await track.load(.naturalSize),
               let transform = try? await track.load(.preferredTransform) {
                let shown = natural.applying(transform)
                if abs(shown.height) > 0, loadedURL == target {
                    aspect = abs(shown.width) / abs(shown.height)
                }
            }
        }
    }
}
