import AppKit
import CryptoKit
import ImageIO
import SwiftUI

/// A chat's library of what it made or shared: its images, newest first (images the agent
/// generated, and screenshots, renders and proofs its replies pointed to), and its other
/// files. Clicking an image opens it in the image viewer; its circles pick images to add to
/// the chat.
struct ChatImageGallery: View {
    @Environment(AppModel.self) private var model
    let session: ChatSession
    let onOpen: (Attachment) -> Void
    /// Puts the chosen images in the message box, ready to send back to the chat.
    var onAdd: ([URL]) -> Void = { _ in }
    @Environment(\.dismiss) private var dismiss
    @State private var images: [GalleryImage] = []
    @State private var loaded = false
    @State private var selected: [String] = []   // Paths, in the order you picked them.
    /// Images or Files.
    @AppStorage("chatLibraryShows") private var shows = "images"

    struct GalleryImage: Identifiable, Hashable {
        var id: String { url.path }
        var url: URL
        var date: Date
    }

    /// Images in the chat, found by scanning its replies. Files that are gone are skipped.
    static func collect(_ session: ChatSession) -> [GalleryImage] {
        let candidates = extractCandidateURLs(from: session)
        return resolveAndDedupe(candidates)
    }

    /// Extracts candidate URLs on `@MainActor`, then runs disk stats and SHA-256 deduplication off-main.
    static func collectAsync(_ session: ChatSession) async -> [GalleryImage] {
        let candidates = extractCandidateURLs(from: session)
        return await Task.detached(priority: .userInitiated) {
            Self.resolveAndDedupe(candidates)
        }.value
    }

    private static func extractCandidateURLs(from session: ChatSession) -> [URL] {
        var candidates: [URL] = []
        let folder = session.workingFolder
        for item in session.items {
            switch item.kind {
            case .image:
                if let attachments = item.attachments {
                    for attachment in attachments { candidates.append(attachment.url) }
                }
            case .assistant where item.phase == .final:
                candidates.append(contentsOf: ChatSession.referencedImages(in: item.text, folder: folder))
            default:
                break
            }
        }
        return candidates
    }

    nonisolated private static func resolveAndDedupe(_ candidates: [URL]) -> [GalleryImage] {
        let fm = FileManager.default
        var seen = Set<String>()
        var found: [GalleryImage] = []
        for url in candidates {
            guard MediaKind.isStillImage(url.path) || url.pathExtension.lowercased() == "gif",
                  seen.insert(url.path).inserted, fm.fileExists(atPath: url.path) else { continue }
            let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            found.append(GalleryImage(url: url, date: date))
        }
        return dedupe(found.reversed())
    }

    /// The generator's raw output and the copy the agent saved under a real name are often
    /// the same picture: keep one, preferring the named file. Only same-size files are hashed.
    nonisolated private static func dedupe(_ images: [GalleryImage]) -> [GalleryImage] {
        func size(_ url: URL) -> Int { (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? -1 }
        func generated(_ url: URL) -> Bool { url.lastPathComponent.hasPrefix("exec-") }
        let sizes = images.map { size($0.url) }
        let counts = Dictionary(sizes.map { ($0, 1) }, uniquingKeysWith: +)
        var kept: [String: Int] = [:]   // content key -> index in result
        var result: [GalleryImage] = []
        for (image, size) in zip(images, sizes) {
            guard size > 0, counts[size, default: 0] > 1, let data = try? Data(contentsOf: image.url) else { result.append(image); continue }
            let key = "\(size)-" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            if let index = kept[key] {
                if generated(result[index].url), !generated(image.url) { result[index] = image }
            } else {
                kept[key] = result.count
                result.append(image)
            }
        }
        return result
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Library \u{00B7} \(session.title)").font(.headline).lineLimit(1)
                Picker("Show", selection: $shows) {
                    Text(loaded ? "Images \(images.count)" : "Images").tag("images")
                    Text("Files").tag("files")
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                Spacer()
                // Picking is for images.
                if shows != "files" {
                    if selected.isEmpty {
                        Text("Click the circles to pick images to add to the session").font(.caption).foregroundStyle(.secondary)
                    } else {
                        Button("Clear") { selected = [] }
                        Button("Add \(selected.count) to Session") {
                            onAdd(selected.map { URL(fileURLWithPath: $0) })
                            dismiss()
                        }
                        .keyboardShortcut(.defaultAction)
                        .buttonStyle(.borderedProminent)
                    }
                }
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(16)
            Divider()
            if shows == "files" {
                SessionFileGrid(session: session).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if !loaded {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if images.isEmpty {
                ContentUnavailableView("No images yet", systemImage: "photo.on.rectangle",
                                       description: Text("Images the agent makes, and screenshots or renders it shows you, collect here."))
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 180, maximum: 260), spacing: 12)], spacing: 12) {
                        ForEach(images) { image in tile(image) }
                    }
                    .padding(16)
                }
            }
        }
        .frame(minWidth: 720, idealWidth: 960, minHeight: 520, idealHeight: 720)
        .task {
            await model.prepareLibraryTranscript(session)
            images = await Self.collectAsync(session)
            loaded = true
        }
    }

    private func tile(_ image: GalleryImage) -> some View {
        Button { annotate(image) } label: {
            VStack(alignment: .leading, spacing: 4) {
                GalleryThumbnail(url: image.url)
                    .frame(height: 170)
                    .frame(maxWidth: .infinity)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.05)))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(isSelected(image) ? Color.accentColor : Color.primary.opacity(0.1), lineWidth: isSelected(image) ? 3 : 1))
                    .overlay(alignment: .topTrailing) { checkmark(image) }
                Text(image.url.lastPathComponent).font(.caption).lineLimit(1).truncationMode(.middle)
                Text(image.date.formatted(date: .abbreviated, time: .shortened)).font(.caption2).foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("View and annotate \(image.url.lastPathComponent)")
        // ⌘-click picks it too, like Finder.
        .simultaneousGesture(TapGesture().modifiers(.command).onEnded { toggle(image) })
        .contextMenu {
            Button("Annotate Image…") { annotate(image) }
            Button(isSelected(image) ? "Deselect" : "Select") { toggle(image) }
            Button("Add to Session") { onAdd([image.url]); dismiss() }
            Divider()
            Button("Copy Image") { ImageClipboard.copy(image.url) }
            Button("Open in Preview") { NSWorkspace.shared.open(image.url) }
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([image.url]) }
        }
    }

    private func annotate(_ image: GalleryImage) {
        let attachment = Attachment(name: image.url.lastPathComponent, path: image.url.path,
                                    mediaType: "image/" + image.url.pathExtension.lowercased(), kind: .image)
        dismiss()
        // The viewer is a sheet too: open it once this one has gone.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { onOpen(attachment) }
    }
}

extension ChatImageGallery {
    fileprivate func isSelected(_ image: GalleryImage) -> Bool { selected.contains(image.url.path) }

    fileprivate func toggle(_ image: GalleryImage) {
        if let index = selected.firstIndex(of: image.url.path) { selected.remove(at: index) } else { selected.append(image.url.path) }
    }

    /// A circle on each tile: click it to pick the image; it shows its place in the order.
    fileprivate func checkmark(_ image: GalleryImage) -> some View {
        Button { toggle(image) } label: {
            ZStack {
                Circle().fill(isSelected(image) ? Color.accentColor : Color.black.opacity(0.35))
                Circle().strokeBorder(.white, lineWidth: 1.5)
                if let index = selected.firstIndex(of: image.url.path) {
                    Text("\(index + 1)").font(.caption.weight(.bold)).foregroundStyle(.white)
                }
            }
            .frame(width: 24, height: 24)
            .padding(8)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(isSelected(image) ? "Deselect" : "Select to add to the session")
        .accessibilityLabel(isSelected(image) ? "Deselect \(image.url.lastPathComponent)" : "Select \(image.url.lastPathComponent)")
    }
}

/// A downsized thumbnail, loaded off the main thread and cached across renders.
struct GalleryThumbnail: View {
    let url: URL
    var maxPixels: Int = 600
    @State private var image: NSImage?

    init(url: URL, maxPixels: Int = 600) {
        self.url = url
        self.maxPixels = maxPixels
        _image = State(initialValue: TranscriptImages.cachedThumbnail(url, maxPixels: maxPixels))
    }

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fit)
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .task(id: "\(maxPixels)|\(url.path)") {
            guard image == nil else { return }
            image = await TranscriptImages.thumbnail(url, maxPixels: maxPixels)
        }
    }
}
