import Foundation
import Observation

/// Per-skill metadata stored in `~/Chatterbox/Skills/Skills.json`.
/// Skill folders live flat at `~/Chatterbox/Skills/<slug>/SKILL.md` so skill IDs (slugs)
/// never break when a skill is re-categorized.
struct SkillMetadata: Codable, Equatable, Hashable, Sendable {
    var categories: [String] = []
    var displayName: String?
    var summary: String?

    var isEmpty: Bool {
        categories.isEmpty
            && (displayName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            && (summary?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }

    init(categories: [String] = [], displayName: String? = nil, summary: String? = nil) {
        self.categories = categories
        self.displayName = displayName
        self.summary = summary
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        categories = try c.decodeIfPresent([String].self, forKey: .categories) ?? []
        displayName = try c.decodeIfPresent(String.self, forKey: .displayName)
        summary = try c.decodeIfPresent(String.self, forKey: .summary)
    }
}

/// On-disk metadata catalog (`~/Chatterbox/Skills/Skills.json`).
struct SkillCatalogStore: Codable, Equatable, Sendable {
    var version: Int = 1
    /// Ordered category labels shown as filter chips and quick-add groups.
    var categories: [String] = []
    /// Per-skill metadata keyed by canonical folder slug.
    var skills: [String: SkillMetadata] = [:]

    init(version: Int = 1, categories: [String] = [], skills: [String: SkillMetadata] = [:]) {
        self.version = version
        self.categories = categories
        self.skills = skills
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        categories = try c.decodeIfPresent([String].self, forKey: .categories) ?? []
        skills = try c.decodeIfPresent([String: SkillMetadata].self, forKey: .skills) ?? [:]
    }
}

/// One managed skill in `~/Chatterbox/Skills/<id>/`.
struct SkillEntry: Identifiable, Hashable, Sendable {
    /// Canonical folder slug (`~/Chatterbox/Skills/<id>`).
    var id: String
    /// Display name (custom metadata override, YAML frontmatter `name`, or title-cased slug).
    var name: String
    /// Short summary (custom metadata override, YAML frontmatter `description`, or first paragraph).
    var description: String
    /// Category tags from `Skills.json`.
    var categories: [String]
    /// Absolute path to `~/Chatterbox/Skills/<id>`.
    var folderPath: String
    /// Absolute path to `~/Chatterbox/Skills/<id>/SKILL.md`.
    var skillFilePath: String
    /// True when the skill folder contains companion resources beyond `SKILL.md`.
    var hasSupportFiles: Bool
}

enum SkillCatalogError: LocalizedError {
    case invalidSlug
    case alreadyExists(String)
    case notFound(String)
    case noSkillsFound(String)

    var errorDescription: String? {
        switch self {
        case .invalidSlug:
            return "Skill slug must contain letters or numbers."
        case .alreadyExists(let slug):
            return "A skill named \u{201C}\(slug)\u{201D} already exists in the Skills directory."
        case .notFound(let slug):
            return "Skill \u{201C}\(slug)\u{201D} was not found."
        case .noSkillsFound(let path):
            return "No SKILL.md files were found in \(path)."
        }
    }
}

/// Canonical directory of managed skills (`~/Chatterbox/Skills/`, Dev: `~/Chatterbox Dev/Skills/`).
/// Both the Mac app and background service read from this catalog so every scope (Global,
/// Playbook, Hub, Space, Agent, Chat) selects against stable skill slugs instead of raw folders.
enum SkillCatalog {
    static var directory: URL { RuntimePaths.skillsDirectory }
    static var metadataFile: URL { directory.appendingPathComponent("Skills.json") }

    static let defaultCategories: [String] = [
        "Core",
        "Dev",
        "Frontend",
        "iOS & Mac",
        "Design & Visual",
        "3D & CAD",
        "Print & Editorial",
        "Photon",
        "Higgsfield",
        "Pixel Art",
    ]

    /// Normalizes a raw name or folder into a safe lowercase slug (`[a-z0-9-]`).
    static func normalizeSlug(_ raw: String) -> String {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cleaned = lower.replacingOccurrences(of: "[^a-z0-9_-]+", with: "-", options: .regularExpression)
            .replacingOccurrences(of: "-+", with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-_"))
        return cleaned
    }

    static func cleanCategory(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
    }

    /// Ensures `~/Chatterbox/Skills/` exists on disk.
    @discardableResult
    static func ensureDirectory() -> URL {
        let dir = directory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private struct FileStamp: Equatable {
        let path: String
        let inode: UInt64
        let mtimeSec: Int
        let mtimeNsec: Int
        let size: Int64

        static func of(_ url: URL) -> FileStamp? {
            var st = stat()
            guard stat(url.path, &st) == 0 else { return nil }
            return FileStamp(path: url.path, inode: st.st_ino, mtimeSec: st.st_mtimespec.tv_sec,
                             mtimeNsec: st.st_mtimespec.tv_nsec, size: st.st_size)
        }
    }

    private static let storeCacheLock = NSLock()
    private nonisolated(unsafe) static var storeCache: (stamp: FileStamp, value: SkillCatalogStore)?

    static func loadStore() -> SkillCatalogStore {
        let url = metadataFile
        guard let stamp = FileStamp.of(url) else {
            storeCacheLock.lock(); storeCache = nil; storeCacheLock.unlock()
            return SkillCatalogStore()
        }
        storeCacheLock.lock()
        if let cached = storeCache, cached.stamp == stamp {
            storeCacheLock.unlock()
            return cached.value
        }
        storeCacheLock.unlock()
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(SkillCatalogStore.self, from: data)
        else {
            return SkillCatalogStore()
        }
        storeCacheLock.lock()
        storeCache = (stamp, decoded)
        storeCacheLock.unlock()
        return decoded
    }

    static func saveStore(_ store: SkillCatalogStore) throws {
        var cleaned = store
        var seenCats: [String] = []
        for cat in store.categories.map(cleanCategory) where !cat.isEmpty {
            if !seenCats.contains(where: { $0.caseInsensitiveCompare(cat) == .orderedSame }) {
                seenCats.append(cat)
            }
        }
        cleaned.categories = seenCats
        var nextSkills: [String: SkillMetadata] = [:]
        for (rawID, meta) in store.skills {
            let id = normalizeSlug(rawID)
            guard !id.isEmpty else { continue }
            var m = meta
            var cats: [String] = []
            for cat in m.categories.map(cleanCategory) where !cat.isEmpty {
                if !cats.contains(where: { $0.caseInsensitiveCompare(cat) == .orderedSame }) {
                    cats.append(cat)
                }
            }
            m.categories = cats
            if let dn = m.displayName?.trimmingCharacters(in: .whitespacesAndNewlines), dn.isEmpty { m.displayName = nil }
            if let sm = m.summary?.trimmingCharacters(in: .whitespacesAndNewlines), sm.isEmpty { m.summary = nil }
            if !m.isEmpty { nextSkills[id] = m }
        }
        cleaned.skills = nextSkills
        ensureDirectory()
        let url = metadataFile
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(cleaned).write(to: url, options: .atomic)
        let stamp = FileStamp.of(url)
        storeCacheLock.lock()
        storeCache = stamp.map { ($0, cleaned) }
        storeCacheLock.unlock()
    }

    /// Fast O(1) lookup of a canonical skill folder path by slug.
    /// Returns nil if the slug is invalid or `Skills/<slug>/SKILL.md` does not exist.
    static func resolvePath(id: String) -> String? {
        let slug = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !slug.isEmpty, !slug.contains("/"), !slug.contains("\\"), slug != ".", slug != ".." else { return nil }
        let folder = directory.appendingPathComponent(slug, isDirectory: true)
        let skillFile = folder.appendingPathComponent("SKILL.md")
        guard FileManager.default.fileExists(atPath: skillFile.path) else { return nil }
        return folder.path
    }

    /// Lists all managed skills in `~/Chatterbox/Skills/` sorted alphabetically by display name.
    static func list() -> [SkillEntry] {
        let fm = FileManager.default
        let root = directory
        guard let names = try? fm.contentsOfDirectory(atPath: root.path) else { return [] }
        let store = loadStore()
        var entries: [SkillEntry] = []
        for slug in names where !slug.hasPrefix(".") {
            let folderURL = root.appendingPathComponent(slug, isDirectory: true)
            let skillURL = folderURL.appendingPathComponent("SKILL.md")
            guard fm.fileExists(atPath: skillURL.path) else { continue }
            entries.append(makeEntry(slug: slug, folderURL: folderURL, skillURL: skillURL, metadata: store.skills[slug]))
        }
        return entries.sorted {
            let cmp = $0.name.localizedCaseInsensitiveCompare($1.name)
            return cmp == .orderedSame ? ($0.id < $1.id) : (cmp == .orderedAscending)
        }
    }

    static func entry(id: String) -> SkillEntry? {
        guard let path = resolvePath(id: id) else { return nil }
        let folderURL = URL(fileURLWithPath: path, isDirectory: true)
        let skillURL = folderURL.appendingPathComponent("SKILL.md")
        let store = loadStore()
        return makeEntry(slug: id, folderURL: folderURL, skillURL: skillURL, metadata: store.skills[id])
    }

    /// All categories in display order: store's explicit list, then any extra tags found on skills.
    static func allCategories(entries: [SkillEntry]? = nil, store: SkillCatalogStore? = nil) -> [String] {
        let resolvedStore = store ?? loadStore()
        let resolvedEntries = entries ?? list()
        var result: [String] = []
        func appendUnique(_ raw: String) {
            let clean = cleanCategory(raw)
            guard !clean.isEmpty else { return }
            if !result.contains(where: { $0.caseInsensitiveCompare(clean) == .orderedSame }) {
                result.append(clean)
            }
        }
        for cat in resolvedStore.categories { appendUnique(cat) }
        for entry in resolvedEntries {
            for cat in entry.categories { appendUnique(cat) }
        }
        return result
    }

    static func entries(inCategory category: String, from entries: [SkillEntry]? = nil) -> [SkillEntry] {
        let all = entries ?? list()
        return all.filter { entry in
            entry.categories.contains { $0.caseInsensitiveCompare(category) == .orderedSame }
        }
    }

    // MARK: CRUD & Import

    /// Creates a new managed skill folder (`~/Chatterbox/Skills/<slug>/SKILL.md`) and saves its metadata.
    @discardableResult
    static func createSkill(
        slug rawSlug: String,
        name rawName: String,
        description rawDescription: String,
        categories: [String],
        body: String
    ) throws -> SkillEntry {
        let slug = normalizeSlug(rawSlug.isEmpty ? rawName : rawSlug)
        guard !slug.isEmpty else { throw SkillCatalogError.invalidSlug }
        ensureDirectory()
        let folderURL = directory.appendingPathComponent(slug, isDirectory: true)
        let skillURL = folderURL.appendingPathComponent("SKILL.md")
        if FileManager.default.fileExists(atPath: skillURL.path) {
            throw SkillCatalogError.alreadyExists(slug)
        }
        try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)

        let displayName = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        let summary = rawDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        let fmName = displayName.isEmpty ? slug : displayName
        let escapedDesc = summary.replacingOccurrences(of: "\"", with: "\\\"")
        let trimmedBody = body.trimmingCharacters(in: .whitespacesAndNewlines)
        let markdown = """
        ---
        name: \(slug)
        description: "\(escapedDesc.isEmpty ? "Instructions for \(fmName)." : escapedDesc)"
        ---

        # \(fmName)

        \(trimmedBody.isEmpty ? "Describe when and how agents should use this skill." : trimmedBody)
        """
        try Data((markdown + "\n").utf8).write(to: skillURL, options: .atomic)

        var store = loadStore()
        let cleanCats = categories.map(cleanCategory).filter { !$0.isEmpty }
        for cat in cleanCats {
            if !store.categories.contains(where: { $0.caseInsensitiveCompare(cat) == .orderedSame }) {
                store.categories.append(cat)
            }
        }
        store.skills[slug] = SkillMetadata(
            categories: cleanCats,
            displayName: (displayName.isEmpty || displayName == slug) ? nil : displayName,
            summary: nil
        )
        try saveStore(store)
        return makeEntry(slug: slug, folderURL: folderURL, skillURL: skillURL, metadata: store.skills[slug])
    }

    static func updateMetadata(
        id: String,
        categories: [String],
        displayName: String? = nil,
        summary: String? = nil
    ) throws {
        guard resolvePath(id: id) != nil else { throw SkillCatalogError.notFound(id) }
        var store = loadStore()
        let cleanCats = categories.map(cleanCategory).filter { !$0.isEmpty }
        for cat in cleanCats {
            if !store.categories.contains(where: { $0.caseInsensitiveCompare(cat) == .orderedSame }) {
                store.categories.append(cat)
            }
        }
        var meta = store.skills[id] ?? SkillMetadata()
        meta.categories = cleanCats
        if let displayName { meta.displayName = displayName.trimmingCharacters(in: .whitespacesAndNewlines) }
        if let summary { meta.summary = summary.trimmingCharacters(in: .whitespacesAndNewlines) }
        store.skills[id] = meta
        try saveStore(store)
    }

    static func addCategory(_ name: String) throws {
        let clean = cleanCategory(name)
        guard !clean.isEmpty else { return }
        var store = loadStore()
        if !store.categories.contains(where: { $0.caseInsensitiveCompare(clean) == .orderedSame }) {
            store.categories.append(clean)
            try saveStore(store)
        }
    }

    static func renameCategory(from oldName: String, to newName: String) throws {
        let cleanNew = cleanCategory(newName)
        guard !cleanNew.isEmpty else { return }
        var store = loadStore()
        store.categories = store.categories.map {
            $0.caseInsensitiveCompare(oldName) == .orderedSame ? cleanNew : $0
        }
        for (id, var meta) in store.skills {
            meta.categories = meta.categories.map {
                $0.caseInsensitiveCompare(oldName) == .orderedSame ? cleanNew : $0
            }
            store.skills[id] = meta
        }
        try saveStore(store)
    }

    static func removeCategory(_ name: String) throws {
        var store = loadStore()
        store.categories.removeAll { $0.caseInsensitiveCompare(name) == .orderedSame }
        for (id, var meta) in store.skills {
            meta.categories.removeAll { $0.caseInsensitiveCompare(name) == .orderedSame }
            store.skills[id] = meta
        }
        try saveStore(store)
    }

    /// Imports either a single skill folder (containing `SKILL.md`) or a pack folder containing
    /// multiple `<slug>/SKILL.md` subfolders into `~/Chatterbox/Skills/<slug>/`.
    @discardableResult
    static func importFolder(
        from sourceURL: URL,
        categories: [String] = [],
        overwrite: Bool = false
    ) throws -> [SkillEntry] {
        let fm = FileManager.default
        let resolvedSource = sourceURL.resolvingSymlinksInPath()
        var candidates: [(slug: String, url: URL)] = []

        if fm.fileExists(atPath: resolvedSource.appendingPathComponent("SKILL.md").path) {
            let slug = normalizeSlug(resolvedSource.lastPathComponent)
            if !slug.isEmpty { candidates.append((slug, resolvedSource)) }
        } else if let names = try? fm.contentsOfDirectory(atPath: resolvedSource.path) {
            for name in names.sorted() where !name.hasPrefix(".") {
                let child = resolvedSource.appendingPathComponent(name, isDirectory: true).resolvingSymlinksInPath()
                if fm.fileExists(atPath: child.appendingPathComponent("SKILL.md").path) {
                    let slug = normalizeSlug(name)
                    if !slug.isEmpty { candidates.append((slug, child)) }
                }
            }
        }
        guard !candidates.isEmpty else { throw SkillCatalogError.noSkillsFound(sourceURL.path) }

        ensureDirectory()
        var store = loadStore()
        var effectiveCategories = categories.map(cleanCategory).filter { !$0.isEmpty }
        // If importing a multi-skill pack folder with no explicit category, tag it with the pack's name.
        if effectiveCategories.isEmpty && candidates.count > 1 {
            let inferred = humanizeSlug(resolvedSource.lastPathComponent)
            if !inferred.isEmpty { effectiveCategories = [inferred] }
        }
        for cat in effectiveCategories {
            if !store.categories.contains(where: { $0.caseInsensitiveCompare(cat) == .orderedSame }) {
                store.categories.append(cat)
            }
        }

        var imported: [SkillEntry] = []
        for candidate in candidates {
            let destURL = directory.appendingPathComponent(candidate.slug, isDirectory: true)
            let samePlace = destURL.resolvingSymlinksInPath().standardizedFileURL == candidate.url.standardizedFileURL
            if !samePlace {
                if fm.fileExists(atPath: destURL.path) {
                    if overwrite {
                        try fm.removeItem(at: destURL)
                        try fm.copyItem(at: candidate.url, to: destURL)
                    }
                } else {
                    try fm.copyItem(at: candidate.url, to: destURL)
                }
            }
            var meta = store.skills[candidate.slug] ?? SkillMetadata()
            for cat in effectiveCategories where !meta.categories.contains(where: { $0.caseInsensitiveCompare(cat) == .orderedSame }) {
                meta.categories.append(cat)
            }
            store.skills[candidate.slug] = meta
            let skillURL = destURL.appendingPathComponent("SKILL.md")
            if fm.fileExists(atPath: skillURL.path) {
                imported.append(makeEntry(slug: candidate.slug, folderURL: destURL, skillURL: skillURL, metadata: meta))
            }
        }
        try saveStore(store)
        return imported
    }

    /// Removes a skill from `~/Chatterbox/Skills/<id>/` (moving its folder to Trash when possible)
    /// and cleans its metadata from `Skills.json`.
    static func deleteSkill(id: String) throws {
        guard let path = resolvePath(id: id) else { throw SkillCatalogError.notFound(id) }
        let url = URL(fileURLWithPath: path, isDirectory: true)
        let fm = FileManager.default
        if (try? fm.trashItem(at: url, resultingItemURL: nil)) == nil {
            try fm.removeItem(at: url)
        }
        var store = loadStore()
        store.skills.removeValue(forKey: id)
        try saveStore(store)
    }

    // MARK: Parsing

    private static func makeEntry(
        slug: String,
        folderURL: URL,
        skillURL: URL,
        metadata: SkillMetadata?
    ) -> SkillEntry {
        let parsed = parseSkillMarkdown(at: skillURL)
        let metaName = metadata?.displayName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let metaSummary = metadata?.summary?.trimmingCharacters(in: .whitespacesAndNewlines)
        let name: String
        if let metaName, !metaName.isEmpty {
            name = metaName
        } else if let fmName = parsed.name, !fmName.isEmpty {
            name = fmName == slug ? humanizeSlug(slug) : fmName
        } else {
            name = humanizeSlug(slug)
        }
        let description: String
        if let metaSummary, !metaSummary.isEmpty {
            description = metaSummary
        } else {
            description = parsed.description
        }
        let contents = (try? FileManager.default.contentsOfDirectory(atPath: folderURL.path)) ?? []
        let hasSupport = contents.contains { !$0.hasPrefix(".") && $0 != "SKILL.md" }
        return SkillEntry(
            id: slug,
            name: name,
            description: description,
            categories: metadata?.categories ?? [],
            folderPath: folderURL.path,
            skillFilePath: skillURL.path,
            hasSupportFiles: hasSupport
        )
    }

    static func humanizeSlug(_ slug: String) -> String {
        let acronyms: [String: String] = [
            "ios": "iOS",
            "macos": "macOS",
            "mcp": "MCP",
            "ui": "UI",
            "ux": "UX",
            "pdf": "PDF",
            "cad": "CAD",
            "3d": "3D",
            "adhd": "ADHD",
            "cli": "CLI",
            "id": "ID",
            "ai": "AI",
            "html": "HTML",
            "css": "CSS",
            "svg": "SVG",
        ]
        return slug
            .split(whereSeparator: { $0 == "-" || $0 == "_" })
            .map { part in
                let raw = String(part)
                if let special = acronyms[raw.lowercased()] { return special }
                return raw.prefix(1).uppercased() + raw.dropFirst()
            }
            .joined(separator: " ")
    }

    /// Parses YAML frontmatter (`name`, `description`, including multi-line `>` / `|` blocks)
    /// and falls back to the first Markdown heading/paragraph.
    static func parseSkillMarkdown(at url: URL) -> (name: String?, description: String) {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return (nil, "") }
        return parseSkillMarkdown(text: text)
    }

    static func parseSkillMarkdown(text: String) -> (name: String?, description: String) {
        let lines = text.components(separatedBy: .newlines)
        var name: String?
        var description: String?
        var bodyStart = 0

        if lines.first?.trimmingCharacters(in: .whitespaces) == "---" {
            var idx = 1
            var activeBlockKey: String?
            var blockLines: [String] = []

            func flushBlock() {
                guard let key = activeBlockKey else { return }
                let joined = blockLines
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
                    .joined(separator: " ")
                if key == "description" && !joined.isEmpty { description = joined }
                activeBlockKey = nil
                blockLines = []
            }

            while idx < lines.count {
                let line = lines[idx]
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed == "---" {
                    flushBlock()
                    bodyStart = idx + 1
                    break
                }
                if activeBlockKey != nil {
                    if line.hasPrefix(" ") || line.hasPrefix("\t") || trimmed.isEmpty {
                        blockLines.append(line)
                        idx += 1
                        continue
                    } else {
                        flushBlock()
                    }
                }
                if let colon = line.firstIndex(of: ":") {
                    let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                    let rawVal = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    if rawVal == ">" || rawVal == "|" || rawVal == ">-" || rawVal == "|-" {
                        activeBlockKey = key
                        blockLines = []
                    } else if key == "name" {
                        let cleaned = stripQuotes(rawVal)
                        if !cleaned.isEmpty { name = cleaned }
                    } else if key == "description" {
                        let cleaned = stripQuotes(rawVal)
                        if !cleaned.isEmpty { description = cleaned }
                    }
                }
                idx += 1
            }
            flushBlock()
        }

        if name == nil || (description?.isEmpty ?? true) {
            for line in lines.dropFirst(bodyStart) {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard !trimmed.isEmpty else { continue }
                if trimmed.hasPrefix("#") {
                    if name == nil {
                        let heading = trimmed.drop(while: { $0 == "#" || $0 == " " })
                        if !heading.isEmpty { name = String(heading) }
                    }
                    continue
                }
                if (description?.isEmpty ?? true) && !trimmed.hasPrefix("```") && !trimmed.hasPrefix("---") {
                    description = trimmed
                    break
                }
            }
        }
        return (name, description ?? "")
    }

    private static func stripQuotes(_ value: String) -> String {
        var s = value.trimmingCharacters(in: .whitespaces)
        if (s.hasPrefix("\"") && s.hasSuffix("\"")) || (s.hasPrefix("'") && s.hasSuffix("'")) {
            if s.count >= 2 { s = String(s.dropFirst().dropLast()) }
        }
        return s.replacingOccurrences(of: "\\\"", with: "\"")
    }
}

/// Observable cache of `SkillCatalog` for SwiftUI views.
@MainActor @Observable
final class SkillCatalogModel {
    static let shared = SkillCatalogModel()
    private(set) var entries: [SkillEntry] = []
    private(set) var categories: [String] = []
    private(set) var store = SkillCatalogStore()

    private init() {
        reload()
    }

    func reload() {
        let loadedStore = SkillCatalog.loadStore()
        let loadedEntries = SkillCatalog.list()
        store = loadedStore
        entries = loadedEntries
        categories = SkillCatalog.allCategories(entries: loadedEntries, store: loadedStore)
    }

    func entry(id: String) -> SkillEntry? {
        entries.first { $0.id == id }
    }
}
