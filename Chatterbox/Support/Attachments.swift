
#if !CHATTERBOX_HEADLESS
import AppKit
#endif
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// A file the user attached to a message. The file is copied into Application Support,
/// so the chat keeps working if the original moves.
struct Attachment: Codable, Identifiable, Equatable, Hashable {
    enum Kind: String, Codable { case image, pdf, text, document, other }

    var id = UUID()
    var name: String
    /// The app's own copy of the file.
    var path: String
    var mediaType: String
    var kind: Kind
    /// Cached on-disk byte size populated at import time so composer upload meters avoid per-keystroke disk stats.
    var byteCount: Int? = nil

    var url: URL { URL(fileURLWithPath: path) }
}

/// What the user sent: text plus any attachments. Also used for messages sent mid-turn.
struct UserMessage {
    var text: String
    var attachments: [Attachment] = []
}

enum Attachments {
    /// Measure the on-disk originals, including non-image files and queue recalls.
    static func usage(_ files: [Attachment]) -> PromptUpload {
        PromptUpload(bytes: files.reduce(0) { $0 + fileSize($1) })
    }

    private static func fileSize(_ file: Attachment) -> Int {
        if let cached = file.byteCount { return cached }
        return fileSize(at: file.url)
    }

    private static func fileSize(at url: URL) -> Int {
        (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
    }

    static let directory: URL = {
        let root = ProcessInfo.processInfo.environment["CHATTERBOX_DATA_DIR"].map { URL(fileURLWithPath: $0) } ?? Flavor.current.dataDirectory
        let dir = root.appendingPathComponent("Attachments", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    // MARK: - Import

    /// Copies a file into the attachment store, preserving the exact original bytes.
    static func importFile(_ source: URL) throws -> Attachment {
        let type = UTType(filenameExtension: source.pathExtension) ?? .data
        return try importFile(source, name: source.lastPathComponent, type: type)
    }

    private static func importFile(_ source: URL, name: String, type: UTType) throws -> Attachment {
        // Inspect photos and screenshots for their actual format. Design files that macOS also
        // counts as images (Illustrator, Photoshop, EPS, SVG) are kept as the original file.
        if rasterTypes.contains(where: type.conforms(to:)) {
            return try importImage(at: source, name: name)
        }
        let id = UUID()
        let dest = try folder(for: id).appendingPathComponent(safeName(name))
        try FileManager.default.copyItem(at: source, to: dest)
        return Attachment(id: id, name: name, path: dest.path,
                          mediaType: type.preferredMIMEType ?? "application/octet-stream", kind: kind(of: type, at: dest),
                          byteCount: fileSize(at: dest))
    }

    static let rasterTypes: [UTType] = [.png, .jpeg, .gif, .webP, .heic, .heif, .tiff, .bmp]

    /// Imports raw image data, such as a pasted screenshot.
    static func importImageData(_ data: Data, name: String = "Pasted image") throws -> Attachment {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try data.write(to: temp)
        defer { try? FileManager.default.removeItem(at: temp) }
        return try importImage(at: temp, name: name)
    }

    /// Imports an upload from the phone, any type of file: pictures are identified by content, and
    /// everything else is kept as sent under its own name.
    static func importUploadData(_ data: Data, name: String) throws -> Attachment {
        let ext = (name as NSString).pathExtension.lowercased()
        let type = ext.isEmpty ? nil : UTType(filenameExtension: ext)
        if isPicture(data, named: type) { return try importImageData(data, name: name) }
        let isVideo = MediaKind.videoExtensions.contains(ext) || type?.conforms(to: .movie) == true || type?.conforms(to: .video) == true
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + (ext.isEmpty ? "" : "." + safeName(ext)))
        try data.write(to: temp)
        defer { try? FileManager.default.removeItem(at: temp) }
        return try importFile(temp, name: name, type: type ?? (isVideo ? .mpeg4Movie : .data))
    }

    /// Whether an upload is a picture. A photo or paste comes with a plain name ("Photo") or one
    /// that only looks like it has an extension ("Proof v1.2"), so its bytes say; a name that
    /// says it's something else is believed, unless the bytes are plainly a photo's.
    private static func isPicture(_ data: Data, named type: UTType?) -> Bool {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) > 0,
              let actual = (CGImageSourceGetType(source) as String?).flatMap(UTType.init), actual.conforms(to: .image) else { return false }
        if rasterTypes.contains(where: actual.conforms(to:)) { return true }
        return type.map { $0.isDynamic || $0.conforms(to: .image) } ?? true
    }

    private static func importImage(at source: URL, name: String) throws -> Attachment {
        guard let src = CGImageSourceCreateWithURL(source as CFURL, nil),
              CGImageSourceGetCount(src) > 0,
              let type = (CGImageSourceGetType(src) as String?).flatMap(UTType.init) else {
            throw AttachmentError("\(name) isn't an image macOS can read.")
        }
        let id = UUID()
        let filename = imageFilename(name, type: type)
        let dest = try folder(for: id).appendingPathComponent(safeName(filename))
        try FileManager.default.copyItem(at: source, to: dest)
        return Attachment(id: id, name: filename, path: dest.path,
                          mediaType: type.preferredMIMEType ?? "application/octet-stream", kind: .image,
                          byteCount: fileSize(at: dest))
    }

    enum ImageTarget { case claude, bedrock, gemini, codex }

    /// Only change the provider's input, never the transcript or the file. Images outside
    /// an inline envelope travel by path like PDFs, including when copied to a PC.
    static func prepared(_ message: UserMessage, for target: ImageTarget) -> UserMessage {
        var result = message
        // Keep the Gemini CLI frame below 20 MB including base64 and prompt context.
        var remaining = target == .gemini ? 12_000_000 : PromptUpload.limit
        var imageCount = 0
        for i in result.attachments.indices where result.attachments[i].kind == .image {
            let file = result.attachments[i]
            let size = fileSize(file)
            if size > 0, size <= remaining, canEmbed(file, bytes: size, index: imageCount, target: target) {
                remaining -= size
                imageCount += 1
            } else {
                result.attachments[i].kind = .other
            }
        }
        return result
    }

    private static func canEmbed(_ file: Attachment, bytes: Int, index: Int, target: ImageTarget) -> Bool {
        let mime = file.mediaType
        if target == .gemini {
            return ["image/png", "image/jpeg", "image/webp", "image/heic", "image/heif"].contains(mime)
        }
        guard ["image/png", "image/jpeg", "image/webp", "image/gif"].contains(mime) else { return false }
        if target == .codex && mime != "image/gif" { return true }
        guard let src = CGImageSourceCreateWithURL(file.url as CFURL, nil), CGImageSourceGetCount(src) == 1,
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int else { return false }
        if target == .codex { return true }
        // Claude accepts 10 MB of base64 per image, Bedrock accepts 5 MB.
        return index < 20 && max(width, height) <= 8_000 && bytes <= (target == .bedrock ? 3_750_000 : 7_500_000)
    }

    static func inlineImage(_ attachment: Attachment) -> (data: Data, mediaType: String)? {
        guard attachment.kind == .image, let data = try? Data(contentsOf: attachment.url) else { return nil }
        return (data, attachment.mediaType)
    }

    /// Keep an existing matching extension verbatim. A dotted stem such as "Proof v1.2" is still a stem.
    private static func imageFilename(_ name: String, type: UTType) -> String {
        let ext = (name as NSString).pathExtension
        let namedType = UTType(filenameExtension: ext.lowercased())
        if namedType == type { return name }
        let stem = namedType.map { named in rasterTypes.contains(where: named.conforms(to:)) } == true
            ? (name as NSString).deletingPathExtension : name
        return stem + "." + (type.preferredFilenameExtension ?? "png")
    }

    #if !CHATTERBOX_HEADLESS
    /// Import a drop before a provider's temporary representation disappears. The display
    /// name comes from the sender, independently of our sanitized storage path.
    @discardableResult
    static func importDrop(_ provider: NSItemProvider,
                           completion: @escaping (Result<Attachment, Error>) -> Void) -> Bool {
        let suggestedName = provider.suggestedName.flatMap { $0.isEmpty ? nil : $0 }
        if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            _ = provider.loadObject(ofClass: URL.self) { url, error in
                guard let url else {
                    completion(.failure(error ?? AttachmentError("Couldn't read the dropped file.")))
                    return
                }
                completion(Result { try importFile(url) })
            }
        } else if let type = provider.registeredTypeIdentifiers.lazy.compactMap(UTType.init).first(where: { type in
            type.conforms(to: .data) && !rasterTypes.contains(where: type.conforms(to:))
                && type != .data && type != .image
        }) {
            _ = provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, error in
                guard let url else {
                    completion(.failure(error ?? AttachmentError("Couldn't read the dropped file.")))
                    return
                }
                var name = suggestedName ?? url.lastPathComponent
                if name.isEmpty { name = "Dropped file" }
                if (name as NSString).pathExtension.isEmpty, let ext = type.preferredFilenameExtension {
                    name += "." + ext
                }
                completion(Result { try importFile(url, name: name, type: type) })
            }
        } else if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
            provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, error in
                guard let data else {
                    completion(.failure(error ?? AttachmentError("Couldn't read the dropped image.")))
                    return
                }
                completion(Result { try importImageData(data, name: suggestedName ?? "Dropped image") })
            }
        } else {
            return false
        }
        return true
    }
    #endif

    private static func kind(of type: UTType, at url: URL) -> Attachment.Kind {
        if type.conforms(to: .pdf) { return .pdf }
        if [UTType.rtf, .rtfd, .html, .webArchive].contains(where: type.conforms(to:))
            || ["doc", "docx", "odt"].contains(url.pathExtension.lowercased()) {
            return .document
        }
        if type.conforms(to: .text) || type.conforms(to: .sourceCode) || isUTF8Text(url) { return .text }
        return .other
    }

    private static func isUTF8Text(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        let sample = (try? handle.read(upToCount: 8192)) ?? Data()
        return !sample.contains(0) && String(data: sample, encoding: .utf8) != nil
    }

    private static func folder(for id: UUID) throws -> URL {
        let url = directory.appendingPathComponent(id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// File names the Files API accepts: no path separators or reserved characters.
    static func safeName(_ name: String) -> String {
        let bad = CharacterSet(charactersIn: "<>:\"|?*\\/").union(.controlCharacters)
        let cleaned = String(name.unicodeScalars.map { bad.contains($0) ? "_" : Character($0) }).prefix(200)
        return cleaned.isEmpty ? "file" : String(cleaned)
    }

    /// Deletes the app's own copies. Anything outside the attachment store (such as a file
    /// an agent wrote in the user's project, shown as a preview) is never touched.
    static func remove(_ attachments: [Attachment]) {
        let store = directory.standardizedFileURL.path + "/"
        for attachment in attachments {
            let folder = attachment.url.deletingLastPathComponent().standardizedFileURL
            guard folder.path.hasPrefix(store), folder.path != store.dropLast() else { continue }
            try? FileManager.default.removeItem(at: folder)
        }
    }

    /// A reference to a file in place, for previews of files an agent wrote.
    static func reference(_ url: URL) -> Attachment {
        let type = UTType(filenameExtension: url.pathExtension) ?? .data
        return Attachment(name: url.lastPathComponent, path: url.path,
                          mediaType: type.preferredMIMEType ?? "text/html",
                          kind: type.conforms(to: .image) && url.pathExtension.lowercased() != "svg" ? .image : .text,
                          byteCount: fileSize(at: url))
    }

    // MARK: - Pasteboard

    /// Attachments on the pasteboard: copied files first, otherwise image data (screenshots, copied images).
    /// Returns nil when the pasteboard holds nothing to attach, so a normal text paste proceeds.
    #if !CHATTERBOX_HEADLESS
    @MainActor
    static func fromPasteboard(_ pasteboard: NSPasteboard = .general) -> [Attachment]? {
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           !urls.isEmpty {
            return urls.compactMap { try? importFile($0) }
        }
        let imageTypes: [NSPasteboard.PasteboardType] = [.png, .tiff, NSPasteboard.PasteboardType(UTType.jpeg.identifier),
                                                         NSPasteboard.PasteboardType(UTType.heic.identifier)]
        // Rich text copied from a page can carry an image too; paste that as text.
        guard pasteboard.string(forType: .string) == nil,
              let type = pasteboard.availableType(from: imageTypes),
              let data = pasteboard.data(forType: type) else { return nil }
        return (try? importImageData(data)).map { [$0] }
    }

    #endif

    // MARK: - Claude Code content

    /// Content for a Claude Code user message: images inline, other files by path so
    /// Claude Code opens them with its own tools (it reads PDFs, code, and documents).
    static func claudeContent(for message: UserMessage) -> [JSON] {
        var blocks: [JSON] = []
        for image in message.attachments where image.kind == .image {
            guard let data = try? Data(contentsOf: image.url) else { continue }
            blocks.append(["type": "image", "source": ["type": "base64", "media_type": .string(image.mediaType),
                                                         "data": .string(data.base64EncodedString())]])
        }
        var text = message.text
        let files = message.attachments.filter { $0.kind != .image }
        if !files.isEmpty {
            let list = files.map { "- \($0.name): \($0.path)" }.joined(separator: "\n")
            text += (text.isEmpty ? "" : "\n\n") + "Attached files (read them from these paths):\n" + list
        }
        if !text.isEmpty { blocks.append(.text(text)) }
        return blocks
    }
}

struct AttachmentError: LocalizedError {
    var message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
