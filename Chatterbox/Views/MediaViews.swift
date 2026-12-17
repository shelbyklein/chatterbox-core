import AVKit
import ImageIO
import SceneKit
import SwiftUI

/// A GIF, video, Lottie animation or 3D model in the chat, playing (a model turns). Videos loop silently with
/// controls; Open shows the file in its own app.
struct MediaPreview: View {
    let url: URL
    let kind: MediaKind
    @State private var hovering = false

    var body: some View {
        Group {
            switch kind {
            case .animatedImage: AnimatedImage(url: url)
            case .video: LoopingVideo(url: url)
            case .lottie: LottiePreview(url: url, isDotLottie: false)
            case .dotLottie: LottiePreview(url: url, isDotLottie: true)
            case .model3D: ModelPreview(url: url)
            case .usdz: USDZPreview(url: url)
            }
        }
        // Bottom corner: a page preview keeps its own buttons at the top; hidden until hovered so
        // it never covers small sprites, GIFs, or media previews.
        .overlay(alignment: .bottomTrailing) {
            Button { NSWorkspace.shared.open(url) } label: { Label("Open", systemImage: "arrow.up.forward.app") }
                .labelStyle(.titleAndIcon)
                .font(.caption.weight(.medium))
                .buttonStyle(.plain)
                .padding(.horizontal, 7).padding(.vertical, 3)
                .background(.ultraThinMaterial, in: Capsule())
                .padding(6)
                .help("Open \(url.lastPathComponent)")
                .opacity(hovering ? 1 : 0)
                .allowsHitTesting(hovering)
                .animation(.easeOut(duration: 0.14), value: hovering)
        }
        .onHover { hovering = $0 }
        .contextMenu {
            Button("Open") { NSWorkspace.shared.open(url) }
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        }
    }

}

/// Loads and base64-encodes `.lottie`/`.dotLottie` files off the main thread so `MediaPreview.body`
/// never blocks `@MainActor` with synchronous file reads or encoding.
private struct LottiePreview: View {
    let url: URL
    let isDotLottie: Bool
    @State private var pageHTML: String?
    @State private var failed = false

    var body: some View {
        Group {
            if let pageHTML {
                // Near the animation's own size, not the reply's full width.
                HTMLPreview(source: .html(pageHTML), maxHeight: 400).frame(maxWidth: 420)
            } else if failed {
                Text("Couldn't read \(url.lastPathComponent).").foregroundStyle(.secondary)
            } else {
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color.primary.opacity(0.04))
                    .frame(maxWidth: 420, minHeight: 160, maxHeight: 240)
            }
        }
        .task(id: url) {
            let fileURL = url
            let dot = isDotLottie
            let built = await Task.detached(priority: .utility) { () -> String? in
                if dot {
                    return (try? Data(contentsOf: fileURL)).map { MediaKind.dotLottiePage(base64: $0.base64EncodedString()) }
                }
                return (try? String(contentsOf: fileURL, encoding: .utf8)).map(MediaKind.lottiePage(json:))
            }.value
            guard !Task.isCancelled else { return }
            pageHTML = built
            failed = built == nil
        }
    }
}

/// A GIF that animates, at its own size (up to 480 points).
private struct AnimatedImage: View {
    let url: URL
    @State private var size: CGSize?
    @State private var image: NSImage?

    init(url: URL) {
        self.url = url
        // Seen before: show it at once, at its size.
        _image = State(initialValue: TranscriptImages.cachedAnimated(url))
        _size = State(initialValue: TranscriptImages.cachedAnimated(url) == nil ? nil : TranscriptImages.size(of: url))
    }

    var body: some View {
        // Up to its own size but free to shrink: a fixed width here set the whole window's
        // minimum width, because the split view's minimum is the sum of its columns' contents.
        Group {
            if let image {
                AnimatedImageView(image: image)
            } else {
                // Holds the GIF's shape while it's read, so the transcript doesn't jump.
                RoundedRectangle(cornerRadius: 10).fill(.quaternary.opacity(0.5))
            }
        }
        .aspectRatio(size.map { $0.width / max($0.height, 1) } ?? 4 / 3, contentMode: .fit)
        .frame(maxWidth: min(size?.width ?? 480, 480), alignment: .leading)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .task(id: url) {
            if size == nil { size = await TranscriptImages.loadSize(of: url) }
            if image == nil { image = await TranscriptImages.animatedImage(url) }
        }
    }
}

private struct AnimatedImageView: NSViewRepresentable {
    let image: NSImage

    func makeNSView(context: Context) -> NSImageView {
        let view = NSImageView()
        view.animates = true
        view.imageScaling = .scaleProportionallyUpOrDown
        view.canDrawSubviewsIntoLayer = true
        view.image = image
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        return view
    }

    func updateNSView(_ view: NSImageView, context: Context) {
        if view.image !== image { view.image = image }
    }

    static func dismantleNSView(_ view: NSImageView, coordinator: ()) {
        view.animates = false
        view.image = nil
    }

    /// Any size it's offered, at the image's shape, so it never sets a minimum width.
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSImageView, context: Context) -> CGSize? {
        let natural = image.size
        let width = min(proposal.width ?? natural.width, natural.width)
        return CGSize(width: width, height: width * natural.height / max(natural.width, 1))
    }
}

/// A video that plays muted and loops, with the usual controls, at the video's own shape.
private struct LoopingVideo: View {
    let url: URL
    @State private var player: AVQueuePlayer?
    @State private var looper: AVPlayerLooper?
    @State private var aspect: CGFloat = 16 / 9

    var body: some View {
        VideoPlayer(player: player)
            .aspectRatio(aspect, contentMode: .fit)
            .frame(maxWidth: 640, maxHeight: 480)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .task(id: url) {
                teardown()
                let item = AVPlayerItem(url: url)
                let queue = AVQueuePlayer()
                queue.isMuted = true
                looper = AVPlayerLooper(player: queue, templateItem: item)
                player = queue
                queue.play()
                if let track = try? await AVURLAsset(url: url).loadTracks(withMediaType: .video).first,
                   let natural = try? await track.load(.naturalSize), let transform = try? await track.load(.preferredTransform) {
                    guard !Task.isCancelled else { return }
                    let shown = natural.applying(transform)
                    if abs(shown.height) > 0 { aspect = abs(shown.width) / abs(shown.height) }
                }
            }
            .onDisappear { teardown() }
    }

    private func teardown() {
        player?.pause()
        looper?.disableLooping()
        looper = nil
        player?.removeAllItems()
        player = nil
    }
}

/// Screenshots and renders a reply points to: one shown large, or several as a grid of
/// thumbnails. Clicking one opens it in the image viewer.
struct ReplyImages: View {
    let urls: [URL]
    @Environment(\.reviewImage) private var review

    var body: some View {
        if urls.count == 1, let url = urls.first {
            thumbnail(url, maxHeight: 520, maxPixels: 1200).frame(maxWidth: 640, alignment: .leading)
        } else if urls.count > 1 {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 180, maximum: 320), spacing: 8, alignment: .top)], alignment: .leading, spacing: 8) {
                ForEach(urls, id: \.self) { thumbnail($0, maxHeight: 260, maxPixels: 640) }
            }
            .frame(maxWidth: 680, alignment: .leading)
        }
    }

    private func thumbnail(_ url: URL, maxHeight: CGFloat, maxPixels: Int) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Button { review.open(Attachment(name: url.lastPathComponent, path: url.path, mediaType: "image/" + url.pathExtension.lowercased(), kind: .image)) } label: {
                AsyncLocalImage(url: url, maxPixels: maxPixels)
                    .frame(maxHeight: maxHeight)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary))
            }
            .buttonStyle(.plain)
            .help("View \(url.lastPathComponent)")
            HStack(spacing: 12) {
                Text(url.deletingPathExtension().lastPathComponent).foregroundStyle(.secondary).lineLimit(1)
                Button {
                    review.open(Attachment(name: url.lastPathComponent, path: url.path,
                                           mediaType: "image/" + url.pathExtension.lowercased(), kind: .image))
                } label: { Label("Annotate", systemImage: "pencil.tip") }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
                CopyImageButton(url: url, overlayPill: false).foregroundStyle(.secondary)
            }.font(.caption)
        }
        .contextMenu {
            Button("Annotate Image…") {
                review.open(Attachment(name: url.lastPathComponent, path: url.path,
                                       mediaType: "image/" + url.pathExtension.lowercased(), kind: .image))
            }
            Button("Copy Image") { ImageClipboard.copy(url) }
            Button("Open") { NSWorkspace.shared.open(url) }
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        }
    }
}

/// A picture from disk, read once off the main thread and downsized for the chat. Its shape
/// is held from the file's metadata while it loads.
private struct AsyncLocalImage: View {
    let url: URL
    let maxPixels: Int
    @State private var image: NSImage?
    @State private var aspect: CGFloat?

    init(url: URL, maxPixels: Int = 1200) {
        self.url = url
        self.maxPixels = maxPixels
        _image = State(initialValue: TranscriptImages.cachedThumbnail(url, maxPixels: maxPixels))
    }

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fit)
            } else if let aspect {
                RoundedRectangle(cornerRadius: 8).fill(.quaternary.opacity(0.5)).aspectRatio(aspect, contentMode: .fit)
            } else {
                RoundedRectangle(cornerRadius: 8).fill(.quaternary.opacity(0.5)).frame(height: 120)
            }
        }
        .task(id: "\(maxPixels)|\(url.path)") {
            guard image == nil else { return }
            if let size = await TranscriptImages.loadSize(of: url), size.height > 0 { aspect = size.width / size.height }
            image = await TranscriptImages.thumbnail(url, maxPixels: maxPixels, pointsPerPixel: 0.5)
        }
    }
}

/// A GLB, glTF, STL, OBJ or FBX model to turn, zoom and pan (three.js in a web page).
private struct ModelPreview: View {
    let url: URL
    @Environment(\.colorScheme) private var scheme
    @State private var page: String?
    @State private var problem: String?

    var body: some View {
        Group {
            if let page {
                HTMLPreview(source: .html(page), maxHeight: 360).frame(maxWidth: 640)
            } else {
                RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.06))
                    .frame(maxWidth: 640).frame(height: 360)
                    .overlay { if let problem { Text(problem).foregroundStyle(.secondary).padding() } else { ProgressView() } }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .task(id: url) {
            let dark = scheme == .dark
            let file = url
            let result = await Task.detached(priority: .userInitiated) { () -> Result<String, PreviewProblem> in
                let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                guard size <= MediaKind.modelPreviewLimit else { return .failure(PreviewProblem(message: "\(file.lastPathComponent) is too big to preview here (\(size / 1_048_576) MB). Open it to view.")) }
                guard let data = MediaKind.selfContainedModel(file) else { return .failure(PreviewProblem(message: "Couldn't read \(file.lastPathComponent).")) }
                return .success(MediaKind.modelPage(base64: data.base64EncodedString(), ext: file.pathExtension, dark: dark))
            }.value
            switch result {
            case .success(let html): page = html
            case .failure(let failure): problem = failure.message
            }
        }
    }
}

/// A USDZ model to turn and zoom, natively.
private struct USDZPreview: View {
    let url: URL
    @State private var scene: SCNScene?
    @State private var failed = false

    var body: some View {
        Group {
            if let scene {
                SceneView(scene: scene, options: [.allowsCameraControl, .autoenablesDefaultLighting])
            } else {
                Color.primary.opacity(0.06).overlay {
                    if failed { Text("Couldn't show \(url.lastPathComponent).").foregroundStyle(.secondary) } else { ProgressView() }
                }
            }
        }
        .frame(maxWidth: 640).frame(height: 360)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .task(id: url) {
            let file = url
            scene = await Task.detached(priority: .userInitiated) { try? SCNScene(url: file) }.value
            failed = scene == nil
        }
    }
}

/// Why a preview couldn't be made, said to the user.
private struct PreviewProblem: Error { let message: String }


/// Under a reply: what its turn made or linked that the reply didn't name (TurnOutputs):
/// pictures, playable media and PDFs, each opening as named ones do.
struct MadeThisTurn: View {
    let images: [URL]
    let media: [URL]
    let documents: [URL]
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Made this turn", systemImage: "sparkles")
                .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            ReplyImages(urls: images)
            ForEach(media, id: \.self) { url in
                if let kind = MediaKind.of(url) { MediaPreview(url: url, kind: kind).frame(maxWidth: 640, alignment: .leading) }
            }
            if !documents.isEmpty {
                HStack(spacing: 8) {
                    ForEach(documents, id: \.self) { url in
                        Button { openURL(url) } label: { Label(url.lastPathComponent, systemImage: "doc.richtext").lineLimit(1) }
                            .buttonStyle(.bordered)
                            .help("Open \(url.lastPathComponent)")
                    }
                }
            }
        }
        .padding(.top, 2)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("made-this-turn")
    }
}
