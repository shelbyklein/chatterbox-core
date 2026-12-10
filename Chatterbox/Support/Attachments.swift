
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

    var url: URL { URL(fileURLWithPath: path) }
}

/// What the user sent: text plus any attachments. Also used for messages sent mid-turn.
struct UserMessage {
    var text: String
    var attachments: [Attachment] = []
}

enum Attachments {
    /// Claude resizes anything larger, so sending more only costs upload time.
    static let maxImageEdge = 2576
    static let maxImageBytes = 5 * 1024 * 1024

    static let directory: URL = {
        let root = ProcessInfo.processInfo.environment["CHATTERBOX_DATA_DIR"].map { URL(fileURLWithPath: $0) } ?? Flavor.current.dataDirectory
        let dir = root.appendingPathComponent("Attachments", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    // MARK: - Import

    /// Copies a file into the attachment store, converting images Claude can't read (HEIC, TIFF, …).
    static func importFile(_ source: URL) throws -> Attachment {
        let type = UTType(filenameExtension: source.pathExtension) ?? .data
        return try importFile(source, name: source.lastPathComponent, type: type)
    }

    private static func importFile(_ source: URL, name: String, type: UTType) throws -> Attachment {
        // Only photos and screenshots are resized for the agent. Design files that macOS also
        // counts as images (Illustrator, Photoshop, EPS, SVG) are kept as the original file.
        if rasterTypes.contains(where: type.conforms(to:)) {
            return try importImage(at: source, name: name)
        }
        let id = UUID()
        let dest = try folder(for: id).appendingPathComponent(safeName(name))
        try FileManager.default.copyItem(at: source, to: dest)
        return Attachment(id: id, name: name, path: dest.path,
                          mediaType: type.preferredMIMEType ?? "application/octet-stream", kind: kind(of: type, at: dest))
    }

    static let rasterTypes: [UTType] = [.png, .jpeg, .gif, .webP, .heic, .heif, .tiff, .bmp]

    /// Imports raw image data, such as a pasted screenshot.
    static func importImageData(_ data: Data, name: String = "Pasted image") throws -> Attachment {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try data.write(to: temp)
        defer { try? FileManager.default.removeItem(at: temp) }
        return try importImage(at: temp, name: name)
    }

    /// Imports an upload from the phone: videos (and other typed files) keep their original bytes
    /// and extension; images go through `importImageData` for sizing/format normalization.
    static func importUploadData(_ data: Data, name: String) throws -> Attachment {
        let ext = (name as NSString).pathExtension.lowercased()
        let type = ext.isEmpty ? nil : UTType(filenameExtension: ext)
        let isVideo = MediaKind.videoExtensions.contains(ext) || type?.conforms(to: .movie) == true || type?.conforms(to: .video) == true
        if isVideo {
            let finalExt = ext.isEmpty ? "mp4" : ext
            let finalName = ext.isEmpty ? "\(name).\(finalExt)" : name
            let temp = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).\(finalExt)")
            try data.write(to: temp)
            defer { try? FileManager.default.removeItem(at: temp) }
            return try importFile(temp, name: finalName, type: type ?? .mpeg4Movie)
        }
        return try importImageData(data, name: name)
    }

    private static func importImage(at source: URL, name: String) throws -> Attachment {
        guard let src = CGImageSourceCreateWithURL(source as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else {
            throw AttachmentError("\(name) isn't an image macOS can read.")
        }
        let width = props[kCGImagePropertyPixelWidth] as? Int ?? 0
        let height = props[kCGImagePropertyPixelHeight] as? Int ?? 0
        let size = (try? source.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        let sourceType = (CGImageSourceGetType(src) as String?).flatMap(UTType.init) ?? .image
        let native: [UTType] = [.png, .jpeg, .gif, .webP]
        let id = UUID()
        let folder = try folder(for: id)

        // Already fine as-is: keep the original bytes.
        if native.contains(sourceType), max(width, height) <= maxImageEdge, size <= maxImageBytes {
            let filename = imageFilename(name, type: sourceType)
            let dest = folder.appendingPathComponent(safeName(filename))
            try FileManager.default.copyItem(at: source, to: dest)
            return Attachment(id: id, name: filename, path: dest.path,
                              mediaType: sourceType.preferredMIMEType ?? "image/png", kind: .image)
        }

        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: min(max(width, height, 1), maxImageEdge),
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary) else {
            throw AttachmentError("Couldn't convert \(name).")
        }
        let hasAlpha = ![.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo)
        let outType: UTType = hasAlpha ? .png : .jpeg
        let filename = imageFilename(name, type: outType)
        let dest = folder.appendingPathComponent(safeName(filename))
        guard let out = CGImageDestinationCreateWithURL(dest as CFURL, outType.identifier as CFString, 1, nil) else {
            throw AttachmentError("Couldn't convert \(name).")
        }
        CGImageDestinationAddImage(out, image, [kCGImageDestinationLossyCompressionQuality: 0.88] as CFDictionary)
        guard CGImageDestinationFinalize(out) else { throw AttachmentError("Couldn't convert \(name).") }
        return Attachment(id: id, name: filename, path: dest.path,
                          mediaType: outType.preferredMIMEType ?? "image/png", kind: .image)
    }

    // MARK: - Inline (Gemini)

    /// Pictures that go inside a prompt as base64 (Gemini) rather than as a file the agent
    /// reads. Imported screenshots stay PNG at up to 2576 px, often 8 MB each; twelve of them
    /// once made a 120 MB prompt that froze the service. Inline copies are capped well below.
    static let inlineImageEdge = 2048
    static let inlineImageBytes = 1_500_000

    /// The bytes to inline for an image attachment: the file as it is when it's already small
    /// and a type the agent reads, otherwise a JPEG of at most `inlineImageEdge` px, flattened
    /// onto white (transparency doesn't help the agent read a picture). Nil if it can't be read.
    /// Decoding a large picture takes a while: call it off the main thread.
    static func inlineImage(_ attachment: Attachment) -> (data: Data, mediaType: String)? {
        let url = attachment.url
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            return (try? Data(contentsOf: url)).map { ($0, attachment.mediaType) }
        }
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        let width = props?[kCGImagePropertyPixelWidth] as? Int ?? 0
        let height = props?[kCGImagePropertyPixelHeight] as? Int ?? 0
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? Int.max
        let sourceType = (CGImageSourceGetType(src) as String?).flatMap(UTType.init) ?? .image
        if [UTType.png, .jpeg, .gif, .webP].contains(sourceType), width > 0,
           max(width, height) <= inlineImageEdge, size <= inlineImageBytes,
           let data = try? Data(contentsOf: url) {
            return (data, sourceType.preferredMIMEType ?? attachment.mediaType)
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: min(max(width, height, 1), inlineImageEdge),
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary) else { return nil }
        var flat = image
        if ![.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo),
           let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                                   space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) {
            let rect = CGRect(x: 0, y: 0, width: image.width, height: image.height)
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fill(rect)
            context.draw(image, in: rect)
            if let drawn = context.makeImage() { flat = drawn }
        }
        // Step the quality down until it fits; a busy 2048 px screenshot rarely needs more than one step.
        var best: Data?
        for quality in [0.85, 0.7, 0.55] {
            let data = NSMutableData()
            guard let out = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
            CGImageDestinationAddImage(out, flat, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
            guard CGImageDestinationFinalize(out) else { return nil }
            best = data as Data
            if data.length <= inlineImageBytes { break }
        }
        return best.map { ($0, "image/jpeg") }
    }

    /// Keep an existing matching extension verbatim. Only replace a raster extension when
    /// conversion changes the format; a dotted stem such as "Proof v1.2" is still a stem.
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
                          mediaType: type.preferredMIMEType ?? "text/html", kind: type.conforms(to: .image) && url.pathExtension.lowercased() != "svg" ? .image : .text)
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
