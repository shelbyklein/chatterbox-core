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
        MobileSharedMedia.mediaCacheKey(chat: chat, fileID: file.id, revision: file.revision)
    }

    var body: some View {
        Group {
            switch loaded {
            case .gif(let image):
                AnimatedImageView(image: image)
                    .aspectRatio(image.size.width / max(image.size.height, 1), contentMode: .fit)
                    .frame(maxWidth: 360)
                    .accessibilityElement(children: .ignore)
                    .accessibilityAddTraits(.isImage)
                    .accessibilityLabel(file.name)
                    .accessibilityIdentifier("chat-media-\(file.id.uuidString.lowercased())")
            case .video(let url):
                LoopingVideo(url: url).frame(maxWidth: 520)
            case .page(let html):
                HTMLPreview(source: .html(html), maxHeight: 480)
            case .model(let html):
                HTMLPreview(source: .html(html), maxHeight: 360).frame(height: 360)
            case .scene(let scene):
                SceneView(scene: scene, options: [.allowsCameraControl, .autoenablesDefaultLighting]).frame(height: 360)
            case nil:
                RoundedRectangle(cornerRadius: 10).fill(Color(uiColor: .secondarySystemBackground))
                    .frame(height: 160)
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
                        } else {
                            ProgressView()
                        }
                    }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .task(id: LoadRequest(key: mediaKey, active: app.isActive, retry: retry, host: store.connection?.hosts.first)) {
            await load()
        }
    }

    private func load() async {
        guard !Task.isCancelled else { return }
        if loadedKey != mediaKey {
            loaded = nil
            failed = false
            loadedKey = mediaKey
        }
        guard loaded == nil else { return }
        // Instant replay from disk cache when this animation was already fetched.
        if let cached = await MobileMediaCache.shared.load(mediaKey) {
            if Task.isCancelled { return }
            if let decoded = await decode(cached) {
                loaded = decoded
                failed = false
                return
            }
        }
        guard app.isActive else { return }
        failed = false
        for delay in [0.0, 0.75, 2.0] {
            do {
                if delay > 0 { try await Task.sleep(for: .seconds(delay)) }
                let data = try await store.file(file, in: chat)
                try Task.checkCancellation()
                guard let decoded = await decode(data) else {
                    failed = true
                    return
                }
                if Task.isCancelled { return }
                MobileMediaCache.shared.store(data, as: mediaKey)
                loaded = decoded
                failed = false
                return
            } catch {
                // Task cancellation (scroll, transcript refresh, host switch, backgrounding) is
                // ordinary, not a broken file — keep the spinner so the next task loads it cleanly.
                if Task.isCancelled { return }
            }
        }
        guard !Task.isCancelled else { return }
        failed = true
    }

    private func decode(_ data: Data) async -> Loaded? {
        let name = file.name
        let ext = (name as NSString).pathExtension
        let dark = scheme == .dark
        let cacheStem = MobileMediaCache.fileName(for: mediaKey)
        switch MediaKind.of(name: name, contents: { data }) {
        case .animatedImage:
            let image = await Task.detached(priority: .userInitiated) { Self.animatedImage(data) }.value
            return image.map { .gif($0) }
        case .video:
            // AVPlayer plays from a file: keep a copy in temporary storage.
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(cacheStem + "." + ext)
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

    /// A GIF's frames as one animating image, at its own timing.
    nonisolated static func animatedImage(_ data: Data) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return UIImage(data: data) }
        let count = CGImageSourceGetCount(source)
        guard count > 1 else { return UIImage(data: data) }
        var frames: [UIImage] = []
        frames.reserveCapacity(count)
        var duration = 0.0
        for index in 0..<count {
            guard let frame = CGImageSourceCreateImageAtIndex(source, index, nil) else { continue }
            frames.append(UIImage(cgImage: frame))
            let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
            let gif = properties?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
            let delay = (gif?[kCGImagePropertyGIFUnclampedDelayTime] as? Double) ?? (gif?[kCGImagePropertyGIFDelayTime] as? Double) ?? 0.1
            duration += delay < 0.02 ? 0.1 : delay
        }
        guard !frames.isEmpty else { return UIImage(data: data) }
        return UIImage.animatedImage(with: frames, duration: max(duration, 0.1)) ?? frames.first
    }
}

/// UIImageView plays an animated UIImage; SwiftUI's Image shows only its first frame.
struct AnimatedImageView: UIViewRepresentable {
    let image: UIImage

    func makeUIView(context: Context) -> UIImageView {
        let view = UIImageView(image: image)
        view.contentMode = .scaleAspectFit
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        view.startAnimating()
        return view
    }

    func updateUIView(_ view: UIImageView, context: Context) {
        if view.image !== image {
            view.image = image
            view.startAnimating()
        } else if !view.isAnimating {
            view.startAnimating()
        }
    }
}

/// A video that plays muted and loops, with the usual controls.
private struct LoopingVideo: View {
    let url: URL
    @State private var player: AVQueuePlayer?
    @State private var looper: AVPlayerLooper?
    @State private var aspect: CGFloat = 16 / 9

    var body: some View {
        VideoPlayer(player: player)
            .aspectRatio(aspect, contentMode: .fit)
            .task(id: url) {
                let queue = AVQueuePlayer()
                queue.isMuted = true
                looper = AVPlayerLooper(player: queue, templateItem: AVPlayerItem(url: url))
                player = queue
                queue.play()
                if let track = try? await AVURLAsset(url: url).loadTracks(withMediaType: .video).first,
                   let natural = try? await track.load(.naturalSize), let transform = try? await track.load(.preferredTransform) {
                    let shown = natural.applying(transform)
                    if abs(shown.height) > 0 { aspect = abs(shown.width) / abs(shown.height) }
                }
            }
            .onDisappear { player?.pause() }
    }
}
