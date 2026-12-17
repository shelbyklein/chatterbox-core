import Foundation
#if canImport(AppKit) && !CHATTERBOX_HEADLESS
import AppKit
#endif

struct PathLinks {
    static let scheme = "chatterbox-reveal"

    /// Folders to look in for relative paths, most specific first.
    var bases: [String]
    /// Whether disk lookups go through the short-lived memo (see `FileProbe`).
    var cached = true

    /// Looks a path up on disk, or in the memo when `cached`.
    private func probe(_ path: String) -> FileProbe.Result {
        cached ? FileProbe.shared.lookup(path) : FileProbe.read(path)
    }

    /// The folders a reply names in code, then the chat's folder.
    static func context(for text: String, folder: String?) -> PathLinks {
        context(for: text, folder: folder, cached: true)
    }

    static func context(for text: String, folder: String?, cached: Bool) -> PathLinks {
        let pathSpans = cached ? cachedPathSpans(in: text) : extractPathSpans(in: text)
        var bases: [String] = []
        if !pathSpans.isEmpty {
            let links = PathLinks(bases: [], cached: cached)
            for code in pathSpans {
                let path = (code as NSString).expandingTildeInPath
                let found = links.probe(path)
                guard found.exists else { continue }
                let base = found.isDirectory ? path : (path as NSString).deletingLastPathComponent
                if !bases.contains(base) { bases.append(base) }
            }
        }
        if let folder, !bases.contains(folder) { bases.append(folder) }
        return PathLinks(bases: bases, cached: cached)
    }

    private final class CachedSpans: NSObject {
        let spans: [String]
        init(_ spans: [String]) { self.spans = spans }
    }

    private static let pathSpanCache: NSCache<NSString, CachedSpans> = {
        let cache = NSCache<NSString, CachedSpans>()
        cache.countLimit = 400
        cache.totalCostLimit = 4 * 1024 * 1024
        return cache
    }()

    private static func cachedPathSpans(in text: String) -> [String] {
        guard text.utf8.contains(UInt8(ascii: "`")) else { return [] }
        let key = text as NSString
        if let hit = pathSpanCache.object(forKey: key) { return hit.spans }
        let spans = extractPathSpans(in: text)
        pathSpanCache.setObject(CachedSpans(spans), forKey: key, cost: max(text.utf8.count, 1))
        return spans
    }

    private static func extractPathSpans(in text: String) -> [String] {
        codeSpans(in: text).filter { $0.hasPrefix("/") || $0.hasPrefix("~") }
    }

    /// A link for `code` if it names a file or folder that exists.
    func url(for code: String) -> URL? {
        let text = code.trimmingCharacters(in: .whitespaces)
        guard Self.looksLikePath(text), let path = resolve(text) else { return nil }
        var components = URLComponents()
        components.scheme = Self.scheme
        components.path = path
        return components.url
    }

    private func resolve(_ text: String) -> String? {
        let candidates: [String]
        if text.hasPrefix("/") || text.hasPrefix("~") {
            candidates = [(text as NSString).expandingTildeInPath]
        } else {
            candidates = bases.map { ($0 as NSString).appendingPathComponent(text) }
        }
        for candidate in candidates {
            if probe(candidate).exists { return candidate }
            // "file.swift:42" names a line in the file.
            let ns = candidate as NSString
            if let match = Self.lineSuffixRegex?.firstMatch(in: candidate, range: NSRange(location: 0, length: ns.length)) {
                let trimmed = ns.substring(to: match.range.location)
                if probe(trimmed).exists { return trimmed }
            }
        }
        return nil
    }

    /// Something shaped like a path or a file name, before checking the disk.
    private static func looksLikePath(_ text: String) -> Bool {
        guard !text.isEmpty, text.count < 1024, !text.contains("\n"), !text.contains("://") else { return false }
        if text.hasPrefix("/") || text.hasPrefix("~/") || text.hasPrefix("./") || text.hasPrefix("../") { return true }
        if text.contains(" ") { return false }
        if text.contains("/") { return true }
        guard text.contains("."), let regex = fileNameRegex else { return false }
        return regex.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)) != nil
    }

    private static let codeSpan = try? NSRegularExpression(pattern: "`([^`\n]+)`")
    private static let linkTarget = try? NSRegularExpression(pattern: #"\]\(<?([^)>]+)>?\)"#)
    private static let lineSuffixRegex = try? NSRegularExpression(pattern: #":\d+(:\d+)?$"#)
    private static let fileNameRegex = try? NSRegularExpression(pattern: #"^[\w@+\-.]+\.[A-Za-z][A-Za-z0-9]{0,5}$"#)

    private static func codeSpans(in text: String) -> [String] {
        guard text.utf8.contains(UInt8(ascii: "`")), let regex = codeSpan else { return [] }
        let ns = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).map {
            ns.substring(with: $0.range(at: 1)).trimmingCharacters(in: .whitespaces)
        }
    }

    /// Files a reply points to, in code (`out/logo.mp4`) or as links, that exist: absolute,
    /// or found in a folder the reply names, or the chat's folder.
    static func referencedFiles(in text: String, folder: String?) -> [String] {
        // Most replies name nothing; the session lists look through hundreds of them.
        let hasCode = text.utf8.contains(UInt8(ascii: "`")), hasLink = text.utf8.contains(UInt8(ascii: "]"))
        guard hasCode || hasLink else { return [] }
        let context = context(for: text, folder: folder)
        var targets = codeSpans(in: text)
        if hasLink, let regex = linkTarget {
            let ns = text as NSString
            targets += regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range(at: 1)) }
        }
        var seen: [String] = []
        for target in targets {
            let cleaned = target.hasPrefix("file://") ? (URL(string: target)?.path ?? target) : (target.removingPercentEncoding ?? target)
            guard let path = context.url(for: cleaned)?.path, !seen.contains(path) else { continue }
            seen.append(path)
        }
        return seen
    }

    #if canImport(AppKit) && !CHATTERBOX_HEADLESS
    /// Opens a folder in Finder, or shows a file selected in its folder.
    static func reveal(_ url: URL) {
        let path = url.path
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else { return NSSound.beep() }
        let file = URL(fileURLWithPath: path)
        if isDirectory.boolValue, file.pathExtension != "app" {
            NSWorkspace.shared.open(file)
        } else {
            NSWorkspace.shared.activateFileViewerSelecting([file])
        }
    }
    #endif
}

/// A short-lived memo of whether paths exist, so rendering ~40 messages doesn't hit the disk
/// for every code span on every render. Entries expire after `ttl` seconds, so a file the
/// agent has just written becomes a link on the next render after that. Bounded; thread-safe.
final class FileProbe: @unchecked Sendable {
    struct Result: Equatable {
        var exists: Bool
        var isDirectory: Bool
    }

    static let shared = FileProbe()

    private let ttl: TimeInterval
    private let limit: Int
    private let lock = NSLock()
    private var entries: [String: (result: Result, at: TimeInterval)] = [:]

    init(ttl: TimeInterval = 3, limit: Int = 4000) {
        self.ttl = ttl
        self.limit = limit
    }

    static func read(_ path: String) -> Result {
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
        return Result(exists: exists, isDirectory: exists && isDirectory.boolValue)
    }

    func lookup(_ path: String) -> Result {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        if let entry = entries[path], now - entry.at < ttl {
            lock.unlock()
            return entry.result
        }
        lock.unlock()
        let result = Self.read(path)
        lock.lock()
        if entries.count >= limit { entries.removeAll(keepingCapacity: true) }
        entries[path] = (result, now)
        lock.unlock()
        return result
    }
}
