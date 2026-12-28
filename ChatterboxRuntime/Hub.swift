import Foundation

/// A Project or Studio linked into a Vertical Hub without moving its repo or folder on disk.
struct HubSpoke: Codable, Identifiable, Equatable, Hashable {
    enum Kind: String, Codable { case project, studio }
    var id: String { "\(kind.rawValue):\(normalizedTarget)" }
    var kind: Kind
    /// Normalized project folder path (for `.project`) or Studio UUID string (for `.studio`).
    var target: String {
        didSet {
            guard kind == .project else { return }
            let normalized = RuntimePaths.normalize(target)
            if normalized != target { target = normalized }
        }
    }
    /// Optional custom display name for this Space inside the Hub (leaves folder/Studio name on disk untouched).
    var label: String? = nil
    /// Short human role shown on the Hub's Spaces card (e.g. "Website", "Marketing", "iOS App").
    var role: String? = nil
    /// Optional L2 descriptor filename or path inside `<hub>/domains/` (e.g. "web.md").
    var domainFile: String? = nil

    var normalizedTarget: String {
        kind == .project ? target : target.uppercased()
    }

    var trimmedLabel: String? {
        guard let raw = label?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        return raw
    }

    init(kind: Kind, target: String, label: String? = nil, role: String? = nil, domainFile: String? = nil) {
        self.kind = kind
        self.target = kind == .project ? RuntimePaths.normalize(target) : target
        self.label = label
        self.role = role
        self.domainFile = domainFile
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        kind = try c.decode(Kind.self, forKey: .kind)
        let raw = try c.decode(String.self, forKey: .target)
        target = kind == .project ? RuntimePaths.normalize(raw) : raw
        label = try c.decodeIfPresent(String.self, forKey: .label)
        role = try c.decodeIfPresent(String.self, forKey: .role)
        domainFile = try c.decodeIfPresent(String.self, forKey: .domainFile)
    }
}

/// Top-level ICM operational surface encapsulating either:
/// - a **Vertical Hub** (e.g. PlayCase, USA Archery) owning a shared `brand/` Factory + `work/` Product
///   and explicitly linking existing Projects/Studios as spokes without moving repos, or
/// - a **Tag-Backed Hub** (e.g. iPhone Apps) dynamically grouping every Project & Studio tagged with `tagSlug`.
struct Hub: Codable, Identifiable, Equatable, Hashable {
    enum Kind: String, Codable { case vertical, tagBacked }
    var id = UUID()
    var name: String
    var kind: Kind
    /// `~/Chatterbox/Hubs/<Name>` for vertical hubs, or `~/Chatterbox/Tags/<slug>` for tag-backed hubs.
    var folder: String
    /// Explicit linked spokes (used when `kind == .vertical`).
    var spokes: [HubSpoke] = []
    /// Normalized Context Tag slug (used when `kind == .tagBacked`, e.g. `"ios-app"`).
    var tagSlug: String? = nil
    var summary: String? = nil
    var sortOrder: Int? = nil
    var archivedAt: Date? = nil

    init(
        id: UUID = UUID(),
        name: String,
        kind: Kind = .vertical,
        folder: String? = nil,
        spokes: [HubSpoke] = [],
        tagSlug: String? = nil,
        summary: String? = nil,
        sortOrder: Int? = nil,
        archivedAt: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        let normalizedTag = tagSlug.map(ContextTag.normalizeSlug).flatMap { $0.isEmpty ? nil : $0 }
        self.tagSlug = normalizedTag
        if let folder, !folder.isEmpty {
            self.folder = folder
        } else if kind == .tagBacked, let slug = normalizedTag {
            self.folder = RuntimePaths.tagsDirectory.appendingPathComponent(slug, isDirectory: true).path
        } else {
            self.folder = RuntimePaths.hubsDirectory.appendingPathComponent(name, isDirectory: true).path
        }
        self.spokes = spokes
        self.summary = summary
        self.sortOrder = sortOrder
        self.archivedAt = archivedAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decode(String.self, forKey: .name)
        kind = try c.decodeIfPresent(Kind.self, forKey: .kind) ?? .vertical
        let rawSlug = try c.decodeIfPresent(String.self, forKey: .tagSlug)
        let normSlug = rawSlug.map(ContextTag.normalizeSlug).flatMap { $0.isEmpty ? nil : $0 }
        tagSlug = normSlug
        if let f = try c.decodeIfPresent(String.self, forKey: .folder), !f.isEmpty {
            folder = f
        } else if kind == .tagBacked, let slug = normSlug {
            folder = RuntimePaths.tagsDirectory.appendingPathComponent(slug, isDirectory: true).path
        } else {
            folder = RuntimePaths.hubsDirectory.appendingPathComponent(name, isDirectory: true).path
        }
        spokes = try c.decodeIfPresent([HubSpoke].self, forKey: .spokes) ?? []
        summary = try c.decodeIfPresent(String.self, forKey: .summary)
        sortOrder = try c.decodeIfPresent(Int.self, forKey: .sortOrder)
        archivedAt = try c.decodeIfPresent(Date.self, forKey: .archivedAt)
    }

    var trimmedSummary: String { summary?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" }
    var contextFile: String { (folder as NSString).appendingPathComponent("CONTEXT.md") }
    var brandDirectory: String { (folder as NSString).appendingPathComponent("brand") }
    var domainsDirectory: String { (folder as NSString).appendingPathComponent("domains") }
    var workDirectory: String { (folder as NSString).appendingPathComponent("work") }

    static func ordered(_ hubs: [Hub]) -> [Hub] {
        hubs.sorted { a, b in
            if a.kind != b.kind { return a.kind == .vertical }
            switch (a.sortOrder, b.sortOrder) {
            case let (x?, y?) where x != y: return x < y
            case (_?, nil): return true
            case (nil, _?): return false
            default: return a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
        }
    }

    /// Creates `<folder>`, `work/`, and a starter `CONTEXT.md` (plus `brand/` & `domains/` for vertical hubs)
    /// without overwriting any existing files.
    func ensureFolderStructure() {
        let fm = FileManager.default
        try? fm.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try? fm.createDirectory(atPath: workDirectory, withIntermediateDirectories: true)
        if kind == .vertical {
            try? fm.createDirectory(atPath: brandDirectory, withIntermediateDirectories: true)
            try? fm.createDirectory(atPath: domainsDirectory, withIntermediateDirectories: true)
        }
        guard !fm.fileExists(atPath: contextFile) else { return }
        let blurb = trimmedSummary.isEmpty ? "Shared Factory & cross-channel Product root for \(name)." : trimmedSummary
        let template: String
        if kind == .tagBacked, let slug = tagSlug {
            template = """
            # \(name) (`#\(slug)`)

            \(blurb)

            ## Fleet Work (`work/`)
            - Store cross-project initiatives, audits, and checklists in `work/<initiative>/`.
            """
        } else {
            template = """
            # \(name) Hub

            \(blurb)

            ## Write Boundary (Option A)
            - In Hub-root threads, write deliverables to `work/<initiative>/` and edit `CONTEXT.md` or `brand/` only when asked.
            - For code changes inside linked spoke repos, use a spoke-scoped thread (or delegate with `sidequest` / `work`).

            ## Shared Brand Shelf (`brand/`)
            - Add shared voice, visual identity, and domain reference files here.

            ## Active Cross-Channel Work (`work/`)
            - Store nested initiatives under `work/<initiative>/`.
            """
        }
        fm.createFile(atPath: contextFile, contents: Data(template.utf8))
    }

    /// Whether a session in `studio` or `projectFolder` belongs to this Hub as a spoke.
    func matches(studio: Studio?, projectFolder: String?, tagRegistry: ContextTagRegistry) -> Bool {
        guard archivedAt == nil else { return false }
        switch kind {
        case .vertical:
            if let sid = studio?.id.uuidString.uppercased(),
               spokes.contains(where: { $0.kind == .studio && $0.normalizedTarget == sid }) {
                return true
            }
            if let folder = projectFolder, !folder.isEmpty {
                let norm = RuntimePaths.normalize(folder)
                if spokes.contains(where: { $0.kind == .project && $0.normalizedTarget == norm }) {
                    return true
                }
            }
            return false
        case .tagBacked:
            guard let slug = tagSlug, !slug.isEmpty else { return false }
            if let st = studio?.tags, st.contains(where: { ContextTag.normalizeSlug($0) == slug }) {
                return true
            }
            if let folder = projectFolder, !folder.isEmpty,
               tagRegistry.slugs(forProject: folder).contains(slug) {
                return true
            }
            return false
        }
    }

    /// Resolves (and creates if missing) the Markdown context guide for a linked Space inside
    /// `<hub>/domains/<slug>.md` without touching files inside linked git repositories.
    @discardableResult
    func ensureSpaceContextFile(for spoke: HubSpoke, displayName: String) -> (path: String, relativeDomainFile: String) {
        let fm = FileManager.default
        ensureFolderStructure()
        let relative: String
        let fullPath: String
        if let existing = spoke.domainFile?.trimmingCharacters(in: .whitespacesAndNewlines), !existing.isEmpty {
            if existing.hasPrefix("/") {
                fullPath = existing
                relative = existing
            } else {
                relative = existing
                fullPath = (folder as NSString).appendingPathComponent(existing)
            }
        } else {
            let slug = ContextTag.normalizeSlug(displayName)
            let safeSlug = slug.isEmpty ? "space" : slug
            relative = "domains/\(safeSlug).md"
            fullPath = (folder as NSString).appendingPathComponent(relative)
        }
        try? fm.createDirectory(atPath: (fullPath as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        if !fm.fileExists(atPath: fullPath) {
            let roleLine = spoke.role.map { " (\($0))" } ?? ""
            let template = """
            # Space: \(displayName)\(roleLine)

            - **Parent Hub:** \(name) (`\(contextFile)`)
            - **Kind:** \(spoke.kind == .studio ? "Studio" : "Project")
            - **Target:** `\(spoke.target)`

            ## Context & Rules
            - Add Space-specific notes, environments, key files, and guardrails here.
            """
            fm.createFile(atPath: fullPath, contents: Data(template.utf8))
        }
        return (fullPath, relative)
    }

    /// Why a new Space couldn't be made; `message` is what the Mac sheet and the phone show.
    struct SpaceCreationError: Error, Equatable {
        let message: String
        static let notAHub = Self(message: "Spaces can only be added to a Hub, not a Playbook view.")
        static let noName = Self(message: "Give the Space a name.")
        static let tooLong = Self(message: "That name is too long. Keep it under 80 characters.")
        static func taken(_ name: String) -> Self { Self(message: "This Hub already has a Space called \u{201C}\(name)\u{201D}.") }
    }

    /// Folder names a Space can't have: the Hub's own folders, and the ones the workspace sync
    /// between Macs keeps local. It stops syncing altogether when a Space uses one, so a Space
    /// called "Notes" gets `notes-space`.
    static let reservedSpaceFolders: Set<String> = [
        "agent", "domains",
        "work", "drafts", "draft", "tasks", "plans", "notes", "instructions", "output", "outputs",
        "progress", "history", "sessions", "private", "secrets", "credentials", "archives", "archive",
        "build", "dist", "node_modules", "cache", "tmp", "temp", "backups", "logs", "renders",
        "deliverables", "recordings", "__pycache__", "venv",
    ]

    /// Makes a new Space in this Hub, the one way the Mac's sheets and the phone (through the
    /// service) do it: a `<hub>/<slug>` folder with a starter `CONTEXT.md`, its guide in
    /// `domains/<slug>.md`, and the Space linked in. A folder already on disk that isn't one of
    /// this Hub's Spaces is adopted; one that is gets `-2`, `-3`. Nothing existing is overwritten.
    /// The caller saves the Hub.
    @discardableResult
    mutating func createSpace(named rawName: String, role rawRole: String? = nil) throws -> HubSpoke {
        guard kind == .vertical else { throw SpaceCreationError.notAHub }
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw SpaceCreationError.noName }
        guard name.count <= 80 else { throw SpaceCreationError.tooLong }
        let trimmedRole = rawRole?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let role: String? = trimmedRole.isEmpty ? nil : trimmedRole
        let spaceNames = spokes.filter { $0.kind == .project }.map {
            ($0.trimmedLabel ?? URL(fileURLWithPath: $0.target).lastPathComponent).lowercased()
        }
        guard !spaceNames.contains(name.lowercased()) else { throw SpaceCreationError.taken(name) }
        ensureFolderStructure()
        let plain = Studio.threadFolderSlug(from: name)
        let base = Self.reservedSpaceFolders.contains(plain) ? "\(plain)-space" : plain
        let fm = FileManager.default
        let linkedFolders = Set(spokes.filter { $0.kind == .project }.map(\.normalizedTarget))
        let usedGuides = Set(spokes.compactMap { $0.domainFile?.lowercased() })
        // A slug is free when no Space of this Hub uses its folder or guide, and a guide left on
        // disk without its folder (another Space's, renamed) isn't picked up by accident.
        func taken(_ slug: String) -> Bool {
            let path = (folder as NSString).appendingPathComponent(slug)
            let guide = (domainsDirectory as NSString).appendingPathComponent("\(slug).md")
            return linkedFolders.contains(RuntimePaths.normalize(path))
                || usedGuides.contains("domains/\(slug).md")
                || (fm.fileExists(atPath: guide) && !fm.fileExists(atPath: path))
        }
        var slug = base, n = 2
        while taken(slug) {
            slug = "\(base)-\(n)"
            n += 1
        }
        let spaceFolder = (folder as NSString).appendingPathComponent(slug)
        Studio.ensureThreadFolder(at: spaceFolder, name: name, parentName: self.name)
        let spoke = HubSpoke(kind: .project, target: spaceFolder, label: name, role: role, domainFile: "domains/\(slug).md")
        _ = ensureSpaceContextFile(for: spoke, displayName: name)
        spokes.append(spoke)
        return spoke
    }

    /// Lists non-hidden subfolders inside `<hub>/work/` (newest modified first).
    func workInitiatives() -> [(name: String, path: String, modified: Date)] {
        let fm = FileManager.default
        let url = URL(fileURLWithPath: workDirectory, isDirectory: true)
        guard let items = try? fm.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        return items.compactMap { item in
            let vals = try? item.resourceValues(forKeys: [.isDirectoryKey, .contentModificationDateKey])
            guard vals?.isDirectory == true else { return nil }
            return (item.lastPathComponent, item.path, vals?.contentModificationDate ?? .distantPast)
        }.sorted { $0.modified > $1.modified }
    }
}

/// Persists `Hubs.json` and resolves which Hub(s) apply to a session for prompts, mounting, Tools, and Secrets.
enum Hubs {
    static var file: URL { RuntimePaths.data.appendingPathComponent("Hubs.json") }

    static func load(from root: URL = RuntimePaths.data) -> [Hub] {
        (try? Data(contentsOf: root.appendingPathComponent("Hubs.json"))).flatMap(decode) ?? []
    }

    /// nil when the data isn't a list of Hubs (as opposed to an empty one).
    static func decode(_ data: Data) -> [Hub]? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let decoded = try? decoder.decode([Hub].self, from: data) { return decoded }
        return try? JSONDecoder().decode([Hub].self, from: data)
    }

    static func save(_ hubs: [Hub], to root: URL = RuntimePaths.data) throws {
        let url = root.appendingPathComponent("Hubs.json")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoder.encode(hubs).write(to: url, options: .atomic)
    }

    /// Scans `~/Chatterbox/Hubs/` (or isolated test `Hubs/`) for existing vertical Hub folders.
    static func discoverOnDisk(in directory: URL = RuntimePaths.hubsDirectory) -> [Hub] {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: directory.path) else { return [] }
        return names.sorted().compactMap { name -> Hub? in
            guard !name.hasPrefix(".") else { return nil }
            let folderURL = directory.appendingPathComponent(name, isDirectory: true)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: folderURL.path, isDirectory: &isDir), isDir.boolValue else { return nil }
            let contextText = (try? String(contentsOf: folderURL.appendingPathComponent("CONTEXT.md"), encoding: .utf8)) ?? ""
            let summary = contextText.components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .first { !$0.isEmpty && !$0.hasPrefix("#") && !$0.hasPrefix("-") && !$0.hasPrefix("```") }
                .map { String($0.prefix(160)) }
            return Hub(name: name, kind: .vertical, folder: folderURL.path, summary: summary)
        }
    }

    /// Returns candidate Tag-Backed Hubs for any `ContextTag` marked `isHubSurface == true` not already in `existing`.
    static func missingTagBackedHubs(from registry: ContextTagRegistry, existing: [Hub]) -> [Hub] {
        let existingSlugs = Set(existing.filter { $0.kind == .tagBacked && $0.archivedAt == nil }.compactMap(\.tagSlug))
        return registry.activeTags.compactMap { tag -> Hub? in
            guard tag.isHubSurface, !existingSlugs.contains(tag.id) else { return nil }
            return Hub(name: tag.displayHubTitle, kind: .tagBacked, folder: tag.folder, tagSlug: tag.id, summary: tag.summary)
        }
    }

    /// Optional lookup injected by `ConversationRuntime` and `AppModel` so sessions read live in-memory Hubs.
    @MainActor static var lookup: (() -> [Hub])? = nil

    @MainActor static func currentHubs() -> [Hub] {
        if let lookup { return lookup() }
        return load()
    }

    @MainActor static func hub(_ id: UUID?) -> Hub? {
        guard let id else { return nil }
        return currentHubs().first { $0.id == id }
    }

    struct ResolvedContext: Equatable {
        var primary: Hub?
        var all: [Hub]
        var isHubRoot: Bool
        /// What the thread is to its Space, when that has a main thread (SpaceMain).
        var space: SpaceMain.Role? = nil
        var isEmpty: Bool { all.isEmpty }
    }

    /// Resolves which Hub(s) apply to `session`:
    /// - Hub-root thread (`record.hubID != nil`): `isHubRoot = true`, `primary = that Hub`.
    /// - Spoke-scoped thread: `isHubRoot = false`, matches any active Vertical Hub linking this Studio/Project
    ///   and any active Tag-Backed Hub whose `tagSlug` applies to this Studio/Project.
    @MainActor static func resolved(
        for session: ChatSession,
        hubs: [Hub]? = nil,
        tagRegistry: ContextTagRegistry? = nil
    ) -> ResolvedContext {
        let allHubs = (hubs ?? currentHubs()).filter { $0.archivedAt == nil }
        guard !allHubs.isEmpty else { return ResolvedContext(primary: nil, all: [], isHubRoot: false) }
        var context = matching(session, among: allHubs, tagRegistry: tagRegistry)
        if !context.isEmpty, !context.isHubRoot { context.space = SpaceMain.role(of: session, hubs: allHubs) }
        return context
    }

    @MainActor private static func matching(_ session: ChatSession, among allHubs: [Hub], tagRegistry: ContextTagRegistry?) -> ResolvedContext {
        if let hubID = session.record.hubID, let rootHub = allHubs.first(where: { $0.id == hubID }) {
            if let spaceFolder = session.record.threadFolder {
                let reg = tagRegistry ?? ContextTags.load()
                let matched = Hub.ordered(allHubs.filter {
                    $0.id == rootHub.id || $0.matches(studio: nil, projectFolder: spaceFolder, tagRegistry: reg)
                })
                return ResolvedContext(primary: rootHub, all: matched, isHubRoot: false)
            }
            return ResolvedContext(primary: rootHub, all: [rootHub], isHubRoot: true)
        }
        let reg = tagRegistry ?? ContextTags.load()
        let folder = ToolScopes.projectFolder(of: session)
        let matched = Hub.ordered(allHubs.filter { $0.matches(studio: session.studio, projectFolder: folder, tagRegistry: reg) })
        return ResolvedContext(primary: matched.first, all: matched, isHubRoot: false)
    }

    /// Deterministic snapshot key for mid-session diffing (`record.sentHubKey`).
    static func noteKey(for context: ResolvedContext) -> String {
        guard !context.isEmpty else { return "" }
        let mode = context.isHubRoot ? "root" : "spoke"
        let items = context.all.map { hub in
            let spokeList = hub.spokes.map { "\($0.id):\($0.role ?? "")" }.sorted().joined(separator: ",")
            return "\(hub.id.uuidString)\u{1F}\(hub.name)\u{1F}\(hub.folder)\u{1F}\(hub.trimmedSummary)\u{1F}\(spokeList)"
        }.joined(separator: "\u{1E}")
        let space = context.space.map { "\u{1D}\($0.isMain ? "main" : "other")\u{1F}\($0.name)\u{1F}\($0.folder)" } ?? ""
        return "\(mode)\u{1D}\(items)\(space)"
    }

    /// Extra directories mounted for Claude (`--add-dir`) and Gemini (`addDirs`).
    /// Under Option A, Hub-root threads stay scoped to their own Hub folder (`cwd`),
    /// while spoke-scoped threads mount their parent Hub's folder so they can read `CONTEXT.md`/`brand/`
    /// and write deliverables to `work/` without accessing sibling spoke repos.
    static func extraMountDirectories(for context: ResolvedContext) -> [String] {
        guard !context.isEmpty, !context.isHubRoot else { return [] }
        let fm = FileManager.default
        var dirs: [String] = []
        for hub in context.all {
            if fm.fileExists(atPath: hub.folder), !dirs.contains(hub.folder) {
                dirs.append(hub.folder)
            }
        }
        return dirs
    }

    /// Extra writable roots for Codex (`sandbox_workspace_write.writable_roots`).
    /// Option A safety boundary:
    /// - Hub-root threads have `cwd = <hub>/`, so they return `[]` (no write access to linked spoke repos).
    /// - Spoke-scoped threads get `<hub>/work` writable so they can write cross-channel deliverables
    ///   while keeping sibling spoke repos out of `writable_roots`.
    static func codexWritableRoots(for context: ResolvedContext) -> [String] {
        guard !context.isEmpty, !context.isHubRoot else { return [] }
        let fm = FileManager.default
        var roots: [String] = []
        for hub in context.all {
            if fm.fileExists(atPath: hub.workDirectory), !roots.contains(hub.workDirectory) {
                roots.append(hub.workDirectory)
            }
        }
        return roots
    }
}
