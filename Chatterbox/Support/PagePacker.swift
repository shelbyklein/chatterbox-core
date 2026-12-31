import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// A page an agent wrote, with the files it uses folded in as data: the phone gets one file, and
/// its pictures, styles, fonts and scripts would otherwise stay behind on the Mac. What a page may
/// bring along: anything in its own folder (or the web folder it's in), and pictures it names
/// anywhere an ordinary file may be shared from.
enum PagePacker {
    static let pageExtensions: Set<String> = ["html", "htm"]
    /// One file, and all of them, before they're written as text.
    static let fileLimit = 15 * 1024 * 1024, totalLimit = 30 * 1024 * 1024

    static func isPage(_ url: URL) -> Bool { pageExtensions.contains(url.pathExtension.lowercased()) }

    /// The page on its own. One that can't be read as text comes back as it is; nil when it's gone.
    static func pack(_ url: URL) -> Data? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .windowsCP1252) else { return data }
        return Data(Run(page: url).html(text).utf8)
    }

    /// The folder "/" means on the page, and whose files it may use: its own, or the web folder
    /// (public, dist…) at most three levels up in the same project. As the Mac's own preview.
    static func root(for page: URL) -> URL {
        let names: Set<String> = ["public", "dist", "build", "www", "site", "out", "docs", "web", "static"]
        let parent = page.deletingLastPathComponent()
        let home = URL(fileURLWithPath: NSHomeDirectory()).resolvingSymlinksInPath().path
        var folder = parent
        for _ in 0..<4 {
            if folder.path == "/" || folder.path == home { break }
            if names.contains(folder.lastPathComponent.lowercased()) { return folder }
            if FileManager.default.fileExists(atPath: folder.appendingPathComponent(".git").path) { break }
            folder = folder.deletingLastPathComponent()
        }
        return parent
    }

    /// Never hidden files, the system's, or an app's private data (as CompanionDocuments).
    private static func shareable(_ path: String) -> Bool {
        let library = NSHomeDirectory() + "/Library/"
        if path.hasPrefix(library), !path.hasPrefix(library + "Application Support/" + Flavor.current.appName + "/Attachments/") { return false }
        if ["/etc/", "/private/etc/", "/System/", "/Library/", "/dev/", "/usr/", "/var/db/", "/private/var/db/"].contains(where: path.hasPrefix) { return false }
        return !path.split(separator: "/").contains { $0.hasPrefix(".") }
    }

    private static func isPicture(_ path: String) -> Bool {
        UTType(filenameExtension: (path as NSString).pathExtension.lowercased())?.conforms(to: .image) == true
    }

    // MARK: Patterns

    private static func regex(_ pattern: String) -> NSRegularExpression {
        try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }
    private static let attributes = #"(?:"[^"]*"|'[^']*'|[^'">]++)*+"#
    /// A comment; a script or a style with its contents; any other tag.
    private static let pieces = regex("<!--[\\s\\S]*?-->|(<(script|style)\\b\(attributes)>)([\\s\\S]*?)(</\\2\\s*>)|<([a-z][a-z0-9:-]*)\\b\(attributes)>")
    private static let attribute = regex(#"([^\s"'=<>/]+)(\s*=\s*)("[^"]*"|'[^']*'|[^\s"'>]+)"#)
    private static let cssFile = regex(#"url\(\s*("[^"]*"|'[^']*'|&quot;.*?&quot;|[^)"']*?)\s*\)|@import\s+("[^"]*"|'[^']*')"#)

    private static func replace(_ regex: NSRegularExpression, in text: String, with change: (NSTextCheckingResult, NSString) -> String?) -> String {
        let source = text as NSString
        let result = NSMutableString()
        var from = 0
        for match in regex.matches(in: text, range: NSRange(location: 0, length: source.length)) {
            guard let new = change(match, source) else { continue }
            result.append(source.substring(with: NSRange(location: from, length: match.range.location - from)))
            result.append(new)
            from = match.range.upperBound
        }
        guard from > 0 else { return text }
        result.append(source.substring(from: from))
        return result as String
    }

    private static func unquoted(_ value: String) -> String {
        var value = value
        for quote in ["\"", "'", "&quot;"] where value.count >= quote.count * 2 && value.hasPrefix(quote) && value.hasSuffix(quote) {
            value = String(value.dropFirst(quote.count).dropLast(quote.count))
        }
        return value.replacingOccurrences(of: "&amp;", with: "&").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: One page

    private final class Run {
        let folder: URL, root: URL
        var packed: [String: String] = [:]
        var total = 0
        /// The longest side of a picture, in pixels: a phone's full width twice over, less when there are many.
        var side = 1600

        init(page: URL) {
            let page = page.standardizedFileURL.resolvingSymlinksInPath()
            folder = page.deletingLastPathComponent()
            root = PagePacker.root(for: page)
        }

        func html(_ text: String) -> String {
            let pictures = Set(PagePacker.pictureNames(in: text)).count
            side = pictures > 60 ? 900 : pictures > 20 ? 1200 : 1600
            var scripts = ""
            var page = PagePacker.replace(PagePacker.pieces, in: text) { match, source in
                if match.range(at: 1).location != NSNotFound {
                    let kind = source.substring(with: match.range(at: 2)).lowercased()
                    let body = source.substring(with: match.range(at: 3))
                    if kind == "script" { scripts += body + "\n" }
                    return self.tag(source.substring(with: match.range(at: 1)), name: kind, scripts: &scripts)
                        + (kind == "style" ? self.css(body, in: self.folder) : body)
                        + source.substring(with: match.range(at: 4))
                }
                guard match.range(at: 5).location != NSNotFound else { return nil }
                return self.tag(source.substring(with: match.range), name: source.substring(with: match.range(at: 5)).lowercased(), scripts: &scripts)
            }
            var head = ""
            // A page saved to a file is read as Latin-1 when it doesn't say.
            if text.utf8.contains(where: { $0 > 127 }), text.range(of: "charset", options: .caseInsensitive) == nil { head += "<meta charset=\"utf-8\">" }
            head += later(scripts)
            guard !head.isEmpty else { return page }
            // After <head>, or whatever comes before it: never ahead of the doctype.
            for pattern in ["<head\\b[^>]*>", "<html\\b[^>]*>", "<!doctype[^>]*>"] {
                if let place = page.range(of: pattern, options: [.regularExpression, .caseInsensitive]) {
                    page.insert(contentsOf: head, at: place.upperBound)
                    return page
                }
            }
            return head + page
        }

        private func tag(_ tag: String, name: String, scripts: inout String) -> String {
            var found = ""
            let style = name == "link" && tag.range(of: #"rel\s*=\s*["']?[^"'>]*(stylesheet|icon)"#, options: [.regularExpression, .caseInsensitive]) != nil
            var resolvedSource = false
            var result = PagePacker.replace(PagePacker.attribute, in: tag) { match, source in
                let key = source.substring(with: match.range(at: 1)).lowercased()
                let value = PagePacker.unquoted(source.substring(with: match.range(at: 3)))
                let new: String?
                switch key {
                case "src", "poster":
                    if name == "iframe" || name == "frame" { return nil }
                    if name == "script", let file = self.file(value, from: self.folder, picturesAnywhere: false), let code = try? String(contentsOf: file, encoding: .utf8) { found += code + "\n" }
                    new = self.data(value, from: self.folder)
                    if key == "src", new != nil { resolvedSource = true }
                case "href" where style, "href" where name == "image", "xlink:href" where name == "image", "data" where name == "object":
                    new = self.data(value, from: self.folder)
                case "srcset", "imagesrcset":
                    // The largest offered that's here; pictures are sized for the phone anyway.
                    new = value.contains("data:") ? nil : value.split(separator: ",").reversed().lazy
                        .compactMap { $0.split(whereSeparator: \.isWhitespace).first.map(String.init) }
                        .compactMap { self.data($0, from: self.folder) }.first
                case "style":
                    let css = self.css(value, in: self.folder)
                    new = css == value ? nil : css.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "\"", with: "&quot;")
                default: return nil
                }
                return new.map { source.substring(with: match.range(at: 1)) + "=\"" + $0 + "\"" }
            }
            scripts += found
            if resolvedSource, name == "img" {
                // The src holds it now, and a srcset would be chosen over it.
                result = PagePacker.replace(PagePacker.attribute, in: result) { match, source in
                    source.substring(with: match.range(at: 1)).lowercased() == "srcset" ? "" : nil
                }
            }
            return result
        }

        func css(_ text: String, in folder: URL, depth: Int = 0) -> String {
            guard text.contains("url(") || text.contains("@import") || text.contains("URL(") else { return text }
            return PagePacker.replace(PagePacker.cssFile, in: text) { match, source in
                let range = match.range(at: 1).location == NSNotFound ? match.range(at: 2) : match.range(at: 1)
                guard let data = self.data(PagePacker.unquoted(source.substring(with: range)), from: folder, depth: depth + 1) else { return nil }
                return (match.range(at: 1).location == NSNotFound ? "@import " : "") + "url(" + data + ")"
            }
        }

        /// The local file a reference means, if the page may bring it along.
        private func file(_ reference: String, from folder: URL, picturesAnywhere: Bool = true) -> URL? {
            var path = reference
            guard !path.isEmpty, !path.hasPrefix("#"), !path.hasPrefix("//"), path.count < 2000 else { return nil }
            if path.lowercased().hasPrefix("file:") {
                guard let url = URL(string: path), (url.host ?? "").isEmpty || url.host == "localhost" else { return nil }
                path = url.path
            } else {
                guard path.range(of: "^[a-z][a-z0-9+.-]*:", options: [.regularExpression, .caseInsensitive]) == nil else { return nil }
                path = String(path.prefix { $0 != "#" && $0 != "?" })
                path = path.removingPercentEncoding ?? path
            }
            guard !path.isEmpty, !path.contains("\0") else { return nil }
            let places = path.hasPrefix("/") ? [root.appendingPathComponent(path), URL(fileURLWithPath: path)] : [folder.appendingPathComponent(path)]
            for place in places {
                let url = place.standardizedFileURL.resolvingSymlinksInPath()
                guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]), values.isRegularFile == true,
                      let size = values.fileSize, size > 0, PagePacker.shareable(url.path) else { continue }
                // A page kept in the home folder itself doesn't make everything there its own.
                let own = root.path != NSHomeDirectory() && url.path.hasPrefix(root.path + "/")
                    || url.deletingLastPathComponent().path == self.folder.path
                if own || (picturesAnywhere && PagePacker.isPicture(url.path)) { return url }
            }
            return nil
        }

        private func data(_ reference: String, from folder: URL, depth: Int = 0) -> String? {
            guard depth < 6, let url = file(reference, from: folder) else { return nil }
            let result: String
            if let known = packed[url.path] {
                result = known
            } else {
                let ext = url.pathExtension.lowercased()
                let contents: (Data, String)?
                if ext == "css" {
                    contents = (try? String(contentsOf: url, encoding: .utf8)).map { (Data(css($0, in: url.deletingLastPathComponent(), depth: depth).utf8), "text/css") }
                } else if PagePacker.isPicture(url.path), ext != "svg" {
                    contents = PagePacker.picture(url, side: side)
                } else {
                    let type = ["js", "mjs"].contains(ext) ? "text/javascript" : UTType(filenameExtension: ext)?.preferredMIMEType
                    let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? .max
                    contents = size > PagePacker.fileLimit ? nil : (try? Data(contentsOf: url)).map { ($0, type ?? "application/octet-stream") }
                }
                guard let (bytes, type) = contents else { return nil }
                result = "data:\(type);base64," + bytes.base64EncodedString()
                packed[url.path] = result
            }
            guard total + result.utf8.count * 3 / 4 <= PagePacker.totalLimit else { return nil }
            total += result.utf8.count * 3 / 4
            return result
        }

        /// Pictures a script puts on the page as it runs: they're swapped in as they appear.
        private func later(_ scripts: String) -> String {
            var found: [String: String] = [:]
            for name in Set(PagePacker.pictureNames(in: scripts)).sorted() {
                if let data = data(name, from: folder) { found[Self.key(name)] = data; continue }
                // Put together in the script ("images/" + name): the one file of that name below the page.
                let leaf = (name as NSString).lastPathComponent
                for path in below[leaf] ?? [] { if let data = data(path, from: folder) { found[path] = data } }
            }
            guard !found.isEmpty, let json = try? JSONSerialization.data(withJSONObject: found, options: [.sortedKeys]) else { return "" }
            let map = String(decoding: json, as: UTF8.self).replacingOccurrences(of: "</", with: "<\\/")
            return """
            <script>(function(){var f=\(map);function k(s){s=s.split(/[?#]/)[0];try{s=decodeURIComponent(s)}catch(e){}return s.replace(/^(\\.?\\/)+/,'')}\
            function one(e){if(e.tagName!=='IMG')return;var s=e.getAttribute('src');if(!s||s.slice(0,5)==='data:')return;var d=f[k(s)];if(d){e.removeAttribute('srcset');e.src=d}}\
            function all(n){if(n.nodeType!==1)return;one(n);n.querySelectorAll('img').forEach(one)}\
            new MutationObserver(function(l){l.forEach(function(m){if(m.type==='attributes')one(m.target);else m.addedNodes.forEach(all)})})\
            .observe(document,{childList:true,subtree:true,attributes:true,attributeFilter:['src']})})();</script>
            """
        }
        private static func key(_ name: String) -> String {
            var name = name.removingPercentEncoding ?? name
            while name.hasPrefix("/") || name.hasPrefix("./") { name.removeFirst() }
            return name
        }
        /// Pictures below the page by name, as paths from it: three folders deep, the first few hundred.
        private lazy var below: [String: [String]] = {
            var result: [String: [String]] = [:]
            guard folder.path != NSHomeDirectory(),
                  let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return result }
            var seen = 0
            for case let url as URL in files {
                seen += 1
                if seen > 5000 { break }
                if files.level > 3 || url.lastPathComponent == "node_modules" { files.skipDescendants(); continue }
                guard PagePacker.isPicture(url.path) else { continue }
                let path = url.resolvingSymlinksInPath().path
                guard path.hasPrefix(folder.path + "/") else { continue }
                result[url.lastPathComponent, default: []].append(String(path.dropFirst(folder.path.count + 1)))
            }
            return result
        }()
    }

    private static let pictureName = regex(#"["'`(=]\s*([^"'`()<>\n\\]{1,300}?\.(?:png|jpe?g|webp|gif|svg|avif|heic))(?=["'`)?#\s>])"#)
    private static func pictureNames(in text: String) -> [String] {
        let source = text as NSString
        return pictureName.matches(in: text, range: NSRange(location: 0, length: source.length)).map { source.substring(with: $0.range(at: 1)) }
    }

    /// A picture no larger than the phone needs. Small ones, and ones that move, stay as they are.
    static func picture(_ url: URL, side: Int) -> (Data, String)? {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        let type = UTType(filenameExtension: url.pathExtension.lowercased())?.preferredMIMEType ?? "image/png"
        func original() -> (Data, String)? { size > fileLimit ? nil : (try? Data(contentsOf: url)).map { ($0, type) } }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = info[kCGImagePropertyPixelWidth] as? Int, let height = info[kCGImagePropertyPixelHeight] as? Int,
              CGImageSourceGetCount(source) == 1 else { return original() }
        if max(width, height) <= side, size <= 600_000 { return original() }
        let options = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                       kCGImageSourceThumbnailMaxPixelSize: min(side, max(width, height))] as CFDictionary
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else { return original() }
        let clear = info[kCGImagePropertyHasAlpha] as? Bool == true
        let data = NSMutableData()
        guard let output = CGImageDestinationCreateWithData(data, (clear ? UTType.png : .jpeg).identifier as CFString, 1, nil) else { return original() }
        CGImageDestinationAddImage(output, image, [kCGImageDestinationLossyCompressionQuality: 0.82] as CFDictionary)
        guard CGImageDestinationFinalize(output) else { return original() }
        if data.length >= size, size <= fileLimit { return original() }
        return (data as Data, clear ? "image/png" : "image/jpeg")
    }
}
