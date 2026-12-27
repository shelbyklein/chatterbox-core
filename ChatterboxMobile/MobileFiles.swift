import PDFKit
import SwiftUI
import UniformTypeIdentifiers

// Files of any type in a message: picked from the Files app, waiting in the message box, and
// shown under a message already sent.

/// A file type's symbol.
enum MobileFileSymbol {
    static func name(for file: String) -> String {
        guard let type = UTType(filenameExtension: (file as NSString).pathExtension.lowercased()) else { return "doc" }
        if type.conforms(to: .pdf) { return "doc.richtext" }
        if type.conforms(to: .archive) { return "doc.zipper" }
        if type.conforms(to: .spreadsheet) || type.conforms(to: .commaSeparatedText) { return "tablecells" }
        if type.conforms(to: .presentation) { return "rectangle.on.rectangle" }
        if type.conforms(to: .audio) { return "waveform" }
        if type.conforms(to: .audiovisualContent) { return "film" }
        if type.conforms(to: .sourceCode) || type.conforms(to: .json) { return "chevron.left.forwardslash.chevron.right" }
        if type.conforms(to: .text) { return "doc.text" }
        return "doc"
    }
}

extension PendingImage {
    static func isVideo(_ name: String) -> Bool {
        let ext = (name as NSString).pathExtension.lowercased()
        let type = UTType(filenameExtension: ext)
        return MediaKind.videoExtensions.contains(ext) || type?.conforms(to: .movie) == true || type?.conforms(to: .video) == true
    }

    /// Whatever the file is: a picture this phone can read (to mark up before sending), or a file.
    static func picked(from data: Data, name: String) -> PendingImage {
        let type = UTType(filenameExtension: (name as NSString).pathExtension.lowercased())
        // A name without a real extension ("Photo", "Proof v1.2") says nothing: look inside.
        let maybePicture = type.map { $0.isDynamic || $0.conforms(to: .image) } ?? true
        if maybePicture, !data.starts(with: Data("%PDF".utf8)), let picture = make(from: data, name: name) { return picture }
        let page = type?.conforms(to: .pdf) == true
            ? PDFDocument(data: data)?.page(at: 0)?.thumbnail(of: CGSize(width: 96, height: 96), for: .cropBox) : nil
        return PendingImage(preview: page ?? UIImage(), upload: .init(name: name, data: data),
                            fileSymbol: page == nil ? MobileFileSymbol.name(for: name) : nil, isFile: true)
    }

    /// Reads a file picked in the Files app, downloading it first when it's only in iCloud. A
    /// folder, or a document that is one inside (some Pages and Logic files), goes as a zip.
    static func load(_ url: URL) async throws -> PendingImage {
        try await Task.detached(priority: .userInitiated) {
            var name = url.lastPathComponent
            let folder = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            if folder { name += ".zip" }
            var result: Result<Data, Error> = .failure(MobileError(message: "Couldn't read \(name)."))
            var failure: NSError?
            NSFileCoordinator().coordinate(readingItemAt: url, options: folder ? .forUploading : [], error: &failure) { ready in
                result = Result {
                    let usage = PromptUpload(bytes: (try? ready.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                    guard !usage.isOver else {
                        throw MobileError(message: "\(name) is too large (\(usage.label)). Choose a smaller file.")
                    }
                    guard let data = try? Data(contentsOf: ready) else { throw MobileError(message: "Couldn't read \(name).") }
                    return data
                }
            }
            if failure != nil { throw MobileError(message: "Couldn't read \(name).") }
            return picked(from: try result.get(), name: name)
        }.value
    }
}

/// A file in the message box: its first page or a symbol, and its name.
struct PendingFileLabel: View {
    let pending: PendingImage

    var body: some View {
        HStack(spacing: 6) {
            Group {
                if let symbol = pending.fileSymbol {
                    Image(systemName: symbol).foregroundStyle(.secondary)
                } else {
                    Image(uiImage: pending.preview).resizable().aspectRatio(contentMode: .fill)
                }
            }
            .frame(width: 28, height: 28)
            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            Text(pending.upload.name)
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 160, alignment: .leading)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(pending.upload.name)
    }
}

/// A file you sent that isn't a picture, a PDF or something that plays: tap to open it.
struct MobileFileButton: View {
    let file: Companion.File
    let chat: UUID
    @State private var opening = false

    /// The ones no other view in a message shows. A .json counts: it's data far more often than
    /// an animation.
    static func shows(_ file: Companion.File) -> Bool {
        guard !file.isImage, file.mediaType != "application/pdf" else { return false }
        let ext = (file.name as NSString).pathExtension.lowercased()
        return ext != "pdf" && MediaKind.of(name: file.name, contents: { nil }) == nil
    }

    private var detail: String {
        let type = UTType(filenameExtension: (file.name as NSString).pathExtension.lowercased())?.localizedDescription
        let size = file.byteCount.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
        return [type.map { $0.prefix(1).uppercased() + $0.dropFirst() } ?? "File", size ?? "Tap to open"].joined(separator: " \u{00B7} ")
    }

    var body: some View {
        Button { opening = true } label: {
            HStack(spacing: 10) {
                Image(systemName: MobileFileSymbol.name(for: file.name)).font(.title3)
                VStack(alignment: .leading, spacing: 2) {
                    Text(file.name).lineLimit(2)
                    Text(detail).font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Image(systemName: "arrow.up.left.and.arrow.down.right").font(.caption)
            }
            .padding(12)
            .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Open file: " + file.name)
        .fullScreenCover(isPresented: $opening) { MobileLinkedFileViewer(file: file, chat: chat) }
    }
}
