import Foundation

/// A curated horizontal craft tag (e.g. `#wordpress`, `#oxygen`, `#ios-app`, `#meta-ads`)
/// backed by a plain Markdown shelf on disk (`~/Chatterbox/Tags/<slug>/CONTEXT.md`),
/// scoped tools (`ToolScope.tag`), and scoped secrets (`SecretEntry.tags`).
///
/// Only curated tags registered in `ContextTags.json` carry folders, tools, or secrets.
/// Ad-hoc string tags on `ConversationRecord.tags` stay plain UI filter pills unless
/// their slug matches a registered `ContextTag`.
struct ContextTag: Codable, Identifiable, Equatable, Hashable {
    /// Normalized slug, e.g. "ios-app", "wordpress", "oxygen".
    var id: String
    /// Display label, e.g. "iOS App", "WordPress".
    var name: String
    /// Folder holding `CONTEXT.md` (and optional `work/`), usually `~/Chatterbox/Tags/<slug>`.
    var folder: String
    /// One-line routing blurb shown in the L1/L3 catalog so agents know when to read it.
    var summary: String? = nil
    /// When true, this tag can also be promoted to a top-level Tag-Backed Hub (Phase 2/3).
    var isHubSurface: Bool = false
    /// Optional display title when shown as a Hub (e.g. "iPhone Apps").
    var hubTitle: String? = nil
    var sortOrder: Int? = nil
    var archivedAt: Date? = nil

    init(
        id: String,
        name: String,
        folder: String? = nil,
        summary: String? = nil,
        isHubSurface: Bool = false,
        hubTitle: String? = nil,
        sortOrder: Int? = nil,
        archivedAt: Date? = nil
    ) {
        let slug = Self.normalizeSlug(id)
        self.id = slug
        self.name = name
        self.folder = folder ?? RuntimePaths.tagsDirectory.appendingPathComponent(slug, isDirectory: true).path
        self.summary = summary
        self.isHubSurface = isHubSurface
        self.hubTitle = hubTitle
        self.sortOrder = sortOrder
        self.archivedAt = archivedAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let rawID = try c.decode(String.self, forKey: .id)
        let slug = Self.normalizeSlug(rawID)
        id = slug
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? slug
        folder = try c.decodeIfPresent(String.self, forKey: .folder)
            ?? RuntimePaths.tagsDirectory.appendingPathComponent(slug, isDirectory: true).path
        summary = try c.decodeIfPresent(String.self, forKey: .summary)
        isHubSurface = try c.decodeIfPresent(Bool.self, forKey: .isHubSurface) ?? false
        hubTitle = try c.decodeIfPresent(String.self, forKey: .hubTitle)
        sortOrder = try c.decodeIfPresent(Int.self, forKey: .sortOrder)
        archivedAt = try c.decodeIfPresent(Date.self, forKey: .archivedAt)
    }

    /// Lowercase hyphenated slug: "#iOS App" -> "ios-app".
    static func normalizeSlug(_ raw: String) -> String {
        let stripped = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "#"))
            .lowercased()
        let cleaned = stripped.replacingOccurrences(of: "[^a-z0-9]+", with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return cleaned
    }

    var trimmedSummary: String {
        summary?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    var contextFile: String {
        (folder as NSString).appendingPathComponent("CONTEXT.md")
    }

    var displayHubTitle: String {
        let custom = hubTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return custom.isEmpty ? name : custom
    }

    static func ordered(_ tags: [ContextTag]) -> [ContextTag] {
        tags.sorted { a, b in
            switch (a.sortOrder, b.sortOrder) {
            case let (x?, y?) where x != y: return x < y
            case (_?, nil): return true
            case (nil, _?): return false
            default: return a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
        }
    }

    /// Creates the tag folder and a starter `CONTEXT.md` if missing. Never overwrites existing files.
    func ensureFolderAndContextFile() {
        let fm = FileManager.default
        try? fm.createDirectory(atPath: folder, withIntermediateDirectories: true)
        guard !fm.fileExists(atPath: contextFile) else { return }
        let blurb = trimmedSummary.isEmpty ? "Playbook and guardrails for `#\(id)` work." : trimmedSummary
        let template = """
        # Context Tag: `#\(id)` (\(name))

        \(blurb)

        ## Key Rules & Gotchas
        - Add recurring commands, environment notes, and pitfalls here so any session tagged `#\(id)` can pull them on demand.
        """
        fm.createFile(atPath: contextFile, contents: Data(template.utf8))
    }
}

/// Persisted in `ContextTags.json`: the curated tag definitions plus project-folder tag assignments.
/// (Studios store their own `Studio.tags` in `Studios.json`.)
struct ContextTagRegistry: Codable, Equatable {
    var tags: [ContextTag] = []
    /// Normalized project folder path -> sorted unique tag slugs.
    var projectTags: [String: [String]] = [:]

    init(tags: [ContextTag] = [], projectTags: [String: [String]] = [:]) {
        self.tags = tags
        self.projectTags = projectTags
    }

    init(from decoder: Decoder) throws {
        if let list = try? decoder.singleValueContainer().decode([ContextTag].self) {
            tags = list
            projectTags = [:]
            return
        }
        let c = try decoder.container(keyedBy: CodingKeys.self)
        tags = try c.decodeIfPresent([ContextTag].self, forKey: .tags) ?? []
        projectTags = try c.decodeIfPresent([String: [String]].self, forKey: .projectTags) ?? [:]
    }

    var activeTags: [ContextTag] {
        ContextTag.ordered(tags.filter { $0.archivedAt == nil })
    }

    func tag(for rawSlug: String) -> ContextTag? {
        let slug = ContextTag.normalizeSlug(rawSlug)
        guard !slug.isEmpty else { return nil }
        return tags.first { $0.id == slug && $0.archivedAt == nil }
    }

    func slugs(forProject folder: String) -> [String] {
        let norm = RuntimePaths.normalize(folder)
        return projectTags[norm] ?? []
    }

    mutating func setSlugs(_ rawSlugs: [String], forProject folder: String) {
        let norm = RuntimePaths.normalize(folder)
        let valid = Set(tags.filter { $0.archivedAt == nil }.map(\.id))
        let cleaned = Array(Set(rawSlugs.map(ContextTag.normalizeSlug).filter { valid.contains($0) })).sorted()
        if cleaned.isEmpty {
            projectTags.removeValue(forKey: norm)
        } else {
            projectTags[norm] = cleaned
        }
    }

    mutating func toggleTag(_ rawSlug: String, forProject folder: String) {
        let slug = ContextTag.normalizeSlug(rawSlug)
        guard !slug.isEmpty else { return }
        var current = Set(slugs(forProject: folder))
        if current.contains(slug) { current.remove(slug) } else { current.insert(slug) }
        setSlugs(Array(current), forProject: folder)
    }

    mutating func upsert(_ tag: ContextTag) {
        if let i = tags.firstIndex(where: { $0.id == tag.id }) {
            tags[i] = tag
        } else {
            tags.append(tag)
        }
    }

    mutating func removeTag(_ rawSlug: String) {
        let slug = ContextTag.normalizeSlug(rawSlug)
        tags.removeAll { $0.id == slug }
        for key in Array(projectTags.keys) {
            let next = (projectTags[key] ?? []).filter { $0 != slug }
            if next.isEmpty { projectTags.removeValue(forKey: key) } else { projectTags[key] = next }
        }
    }
}

/// Reads and writes `ContextTags.json` and resolves which Context Tags apply to a session.
enum ContextTags {
    static var file: URL { RuntimePaths.data.appendingPathComponent("ContextTags.json") }

    private static let loadLock = NSLock()
    private static var loadCache: (path: String, inode: UInt64, mtime: TimeInterval, size: UInt64, registry: ContextTagRegistry)?

    static func load() -> ContextTagRegistry {
        let url = file
        let path = url.path
        let attrs = try? FileManager.default.attributesOfItem(atPath: path)
        let inode = (attrs?[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        let mtime = (attrs?[.modificationDate] as? Date)?.timeIntervalSinceReferenceDate ?? 0
        let size = (attrs?[.size] as? NSNumber)?.uint64Value ?? 0

        loadLock.lock()
        if let cached = loadCache, cached.path == path, cached.inode == inode, cached.mtime == mtime, cached.size == size {
            let result = cached.registry
            loadLock.unlock()
            return result
        }
        loadLock.unlock()

        let decoded: ContextTagRegistry
        if let data = try? Data(contentsOf: url) {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            decoded = (try? decoder.decode(ContextTagRegistry.self, from: data))
                ?? (try? JSONDecoder().decode(ContextTagRegistry.self, from: data))
                ?? ContextTagRegistry()
        } else {
            decoded = ContextTagRegistry()
        }

        loadLock.lock()
        loadCache = (path, inode, mtime, size, decoded)
        loadLock.unlock()
        return decoded
    }

    static func save(_ registry: ContextTagRegistry) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoder.encode(registry).write(to: file, options: .atomic)
        loadLock.lock()
        loadCache = nil
        loadLock.unlock()
    }

    /// Scans `~/Chatterbox/Tags/` (or isolated test `Tags/`) for existing tag folders that contain
    /// a `CONTEXT.md` file, returning candidate `ContextTag` entries with inferred title & summary.
    static func discoverOnDisk(in directory: URL = RuntimePaths.tagsDirectory) -> [ContextTag] {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: directory.path) else { return [] }
        return names.sorted().compactMap { name -> ContextTag? in
            guard !name.hasPrefix(".") else { return nil }
            let slug = ContextTag.normalizeSlug(name)
            guard !slug.isEmpty else { return nil }
            let folderURL = directory.appendingPathComponent(name, isDirectory: true)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: folderURL.path, isDirectory: &isDir), isDir.boolValue else { return nil }
            let contextURL = folderURL.appendingPathComponent("CONTEXT.md")
            let text = (try? String(contentsOf: contextURL, encoding: .utf8)) ?? ""
            let inferred = inferTitleAndSummary(from: text, fallbackSlug: slug)
            return ContextTag(id: slug, name: inferred.name, folder: folderURL.path, summary: inferred.summary)
        }
    }

    private static func inferTitleAndSummary(from markdown: String, fallbackSlug: String) -> (name: String, summary: String?) {
        let lines = markdown.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
        var name = fallbackSlug.split(separator: "-").map { $0.capitalized }.joined(separator: " ")
        if let heading = lines.first(where: { $0.hasPrefix("# ") }) {
            let cleaned = heading.dropFirst(2)
                .replacingOccurrences(of: "Context Tag:", with: "")
                .replacingOccurrences(of: "`#\(fallbackSlug)`", with: "")
                .trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "()—-:")))
            if !cleaned.isEmpty { name = cleaned }
        }
        let summary = lines.first { line in
            !line.isEmpty && !line.hasPrefix("#") && !line.hasPrefix("```") && !line.hasPrefix("-") && !line.hasPrefix("|")
        }.map { String($0.prefix(140)) }
        return (name, summary)
    }

    /// Resolves every active curated `ContextTag` that applies to `session`, in deterministic order.
    /// Sources: the session's Studio, its Project folder, any parent Studios/Projects of a Desk Agent,
    /// and any curated slug in `session.record.tags` (ad-hoc UI tags not in `ContextTags.json` are ignored).
    @MainActor static func resolvedTags(for session: ChatSession, registry: ContextTagRegistry? = nil) -> [ContextTag] {
        resolvedTags(
            studio: session.studio,
            projectFolder: ToolScopes.projectFolder(of: session),
            sessionTags: session.record.tags,
            agentID: session.record.agentID,
            registry: registry
        )
    }

    @MainActor static func resolvedTags(
        studio: Studio?,
        projectFolder: String?,
        sessionTags: [String]? = nil,
        agentID: UUID? = nil,
        registry: ContextTagRegistry? = nil
    ) -> [ContextTag] {
        let reg = registry ?? load()
        guard !reg.tags.isEmpty else { return [] }
        var rawSlugs = Set<String>()
        if let studioTags = studio?.tags {
            rawSlugs.formUnion(studioTags.map(ContextTag.normalizeSlug))
        }
        if let folder = projectFolder, !folder.isEmpty {
            rawSlugs.formUnion(reg.slugs(forProject: folder))
        }
        if let agentID, let parentScopes = ToolScopes.agentParentScopesLookup?(agentID) {
            for scope in parentScopes {
                switch scope {
                case .studio(let sid):
                    if let parentStudio = ChatSession.studioLookup(sid), let st = parentStudio.tags {
                        rawSlugs.formUnion(st.map(ContextTag.normalizeSlug))
                    }
                case .project(let folder):
                    rawSlugs.formUnion(reg.slugs(forProject: folder))
                case .tag(let slug):
                    rawSlugs.insert(ContextTag.normalizeSlug(slug))
                default:
                    break
                }
            }
        }
        if let sessionTags {
            rawSlugs.formUnion(sessionTags.map(ContextTag.normalizeSlug))
        }
        let active = reg.activeTags.filter { rawSlugs.contains($0.id) }
        return active
    }

    @MainActor static func resolvedSlugs(for session: ChatSession, registry: ContextTagRegistry? = nil) -> [String] {
        resolvedTags(for: session, registry: registry).map(\.id)
    }

    /// Deterministic snapshot key used by `ChatSession.takeContextTagsUpdate()` so mid-session
    /// tag additions/removals/edits are pushed once via `<app_note>`.
    static func noteKey(for tags: [ContextTag]) -> String {
        tags.map { "\($0.id)\u{1F}\($0.folder)\u{1F}\($0.trimmedSummary)" }.joined(separator: "\u{1E}")
    }
}
