import Foundation
import UniformTypeIdentifiers

/// The paired file endpoint resolves IDs within one chat. Only explicit Markdown
/// links opt other files into sharing. Plain code spans still discover PDFs only.
enum CompanionDocuments {
    private static let markdownLinkRegex = try? NSRegularExpression(
        pattern: #"\]\((<[^>\r\n]+>|(?:[^()<>\r\n]|\([^()\r\n]*\))+)\)"#
    )

    private static func links(in text: String, folder: String?) -> [(NSRange, URL)] {
        guard text.contains("]("), let regex = markdownLinkRegex else { return [] }
        let source = text as NSString
        var context: PathLinks?
        return regex.matches(in: text, range: NSRange(location: 0, length: source.length)).compactMap { match in
            var raw = source.substring(with: match.range(at: 1))
            if raw.hasPrefix("<") { raw = String(raw.dropFirst().dropLast()) }
            let path: String
            if let url = URL(string: raw), url.scheme != nil {
                guard url.isFileURL, (url.host ?? "").isEmpty || url.host == "localhost" else { return nil }
                path = url.path
            } else {
                path = raw.removingPercentEncoding ?? raw
            }
            guard !path.isEmpty, !path.hasPrefix("//"), !path.contains("://"), !path.contains("\0") else { return nil }
            let candidates: [String]
            if path.hasPrefix("/") || path.hasPrefix("~/") {
                candidates = [(path as NSString).expandingTildeInPath]
            } else {
                if context == nil { context = PathLinks.context(for: text, folder: folder) }
                candidates = (context?.bases ?? []).compactMap { base in
                    let root = URL(fileURLWithPath: base).resolvingSymlinksInPath()
                    let candidate = root.appendingPathComponent(path).resolvingSymlinksInPath()
                    return candidate.path.hasPrefix(root.path + "/") ? candidate.path : nil
                }
            }
            for candidate in candidates where FileManager.default.fileExists(atPath: candidate) {
                let url = URL(fileURLWithPath: candidate).resolvingSymlinksInPath()
                // Never turn an ordinary Markdown link into a share of hidden files,
                // OS internals, or an app's private data (including pairing credentials).
                let home = FileManager.default.homeDirectoryForCurrentUser.path
                let library = home + "/Library/"
                let attachments = library + "Application Support/" + Flavor.current.appName + "/Attachments/"
                guard !url.path.hasPrefix(library) || url.path.hasPrefix(attachments),
                      !["/etc/", "/private/etc/", "/System/", "/Library/", "/dev/", "/usr/", "/var/db/", "/private/var/db/"].contains(where: { url.path.hasPrefix($0) }),
                      let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isHiddenKey]),
                      values.isRegularFile == true, values.isHidden != true,
                      !url.pathComponents.contains(where: { $0.hasPrefix(".") }) else { return nil }
                return (match.range, url)
            }
            return nil
        }
    }

    static func referencedWithLinks(in text: String, folder: String?) -> (urls: [URL], links: [(NSRange, URL)]) {
        var urls = PathLinks.referencedFiles(in: text, folder: folder)
            .filter { ($0 as NSString).pathExtension.lowercased() == "pdf" }
            .map { URL(fileURLWithPath: $0).resolvingSymlinksInPath() }
        let parsedLinks = links(in: text, folder: folder)
        for (_, url) in parsedLinks where !urls.contains(url) { urls.append(url) }
        return (urls, parsedLinks)
    }

    static func referenced(in text: String, folder: String?) -> [URL] {
        referencedWithLinks(in: text, folder: folder).urls
    }

    static func metadata(id: UUID, url: URL, name: String? = nil) -> Companion.File {
        let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        let revision = values.map { "\($0.contentModificationDate?.timeIntervalSince1970 ?? 0)-\($0.fileSize ?? 0)" }
        let mime = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
        return .init(id: id, name: name ?? url.lastPathComponent, mediaType: mime, isImage: false,
                     revision: revision, byteCount: values?.fileSize.map(Int64.init))
    }

    /// Replace only the phone's copy of the destination, keeping the original label.
    static func rewrite(_ text: String, folder: String?, documents: [(URL, UUID)]) -> String {
        guard !documents.isEmpty, text.contains("](") else { return text }
        return rewrite(text, links: links(in: text, folder: folder), documents: documents)
    }

    static func rewrite(_ text: String, links parsedLinks: [(NSRange, URL)], documents: [(URL, UUID)]) -> String {
        guard !documents.isEmpty, !parsedLinks.isEmpty else { return text }
        let ids = Dictionary(documents.map { ($0.0.resolvingSymlinksInPath().path, $0.1) }, uniquingKeysWith: { first, _ in first })
        var result = text
        for (match, url) in parsedLinks.reversed() {
            guard let id = ids[url.path], let range = Range(match, in: result) else { continue }
            result.replaceSubrange(range, with: "](chatterbox-document://\(id.uuidString))")
        }
        return result
    }
}
