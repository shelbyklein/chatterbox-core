import Foundation

/// A place for messy work that isn't a project: several chats sharing one folder, like a run
/// of creative asks across different apps. Chatterbox makes the folder, and it needn't be a
/// git repo. Each chat in it works in that folder.
struct Studio: Codable, Identifiable, Equatable, Hashable {
    var id = UUID()
    var name: String
    var folder: String
    var createdAt = Date()
    var archivedAt: Date?
    /// Collapsed in the sidebar. Optional so older saves still load.
    var collapsed: Bool?
    /// Custom drag-and-drop position in the Studios list; nil falls back to alphabetical order.
    var sortOrder: Int?
    /// What the Studio is for and where to look (sites, brand guides, tools), given to every
    /// chat in it.
    var instructions: String?
    /// Curated Context Tag slugs assigned to this Studio (e.g. "wordpress", "ios-app").
    /// Optional so older Studios.json files decode untouched.
    var tags: [String]? = nil

    init(id: UUID = UUID(), name: String, folder: String, createdAt: Date = Date(), archivedAt: Date? = nil, collapsed: Bool? = nil, sortOrder: Int? = nil, instructions: String? = nil, tags: [String]? = nil) {
        self.id = id
        self.name = name
        self.folder = folder
        self.createdAt = createdAt
        self.archivedAt = archivedAt
        self.collapsed = collapsed
        self.sortOrder = sortOrder
        self.instructions = instructions
        self.tags = tags
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decode(String.self, forKey: .name)
        folder = try c.decode(String.self, forKey: .folder)
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        archivedAt = try c.decodeIfPresent(Date.self, forKey: .archivedAt)
        collapsed = try c.decodeIfPresent(Bool.self, forKey: .collapsed)
        sortOrder = try c.decodeIfPresent(Int.self, forKey: .sortOrder)
        instructions = try c.decodeIfPresent(String.self, forKey: .instructions)
        tags = try c.decodeIfPresent([String].self, forKey: .tags)
    }

    /// Orders Studios by their saved custom order, with unordered Studios alphabetically after them.
    static func ordered(_ studios: [Studio]) -> [Studio] {
        studios.sorted { a, b in
            switch (a.sortOrder, b.sortOrder) {
            case let (x?, y?) where x != y: return x < y
            case (_?, nil): return true
            case (nil, _?): return false
            default: return a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
        }
    }

    var trimmedInstructions: String { instructions?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" }

    /// The Studio's design guide: a file in its folder that its chats read before visual work
    /// and edit only when the user asks.
    var designFile: String { (folder as NSString).appendingPathComponent("design.md") }

    /// What a chat was last told about this Studio: its instructions, design.md version,
    /// and any bound thread folder.
    var noteKey: String { noteKey(threadFolder: nil) }

    func noteKey(threadFolder: String?) -> String {
        let base = trimmedInstructions + "\u{0}design.md"
        guard let threadFolder, !threadFolder.isEmpty else { return base }
        return base + "\u{0}threadFolder:" + RuntimePaths.normalize(threadFolder)
    }

    /// Normalizes a thread title into a clean folder slug (`"Banner Fall"` -> `"banner-fall"`).
    static func threadFolderSlug(from raw: String) -> String {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var out = ""
        var lastDash = false
        for scalar in lower.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                out.append(Character(scalar))
                lastDash = false
            } else if !lastDash, !out.isEmpty {
                out.append("-")
                lastDash = true
            }
        }
        while out.hasSuffix("-") { out.removeLast() }
        return out.isEmpty ? "thread" : out
    }

    /// Returns `<threadFolder>/CONTEXT.md`.
    static func threadContextFile(for threadFolder: String) -> String {
        (threadFolder as NSString).appendingPathComponent("CONTEXT.md")
    }

    /// Existing non-hidden subfolders directly inside this Studio (sorted alphabetically).
    func existingThreadFolders() -> [(name: String, path: String)] {
        Self.existingSubfolders(in: folder)
    }

    /// Existing non-hidden subfolders directly inside any parent directory.
    static func existingSubfolders(in parentFolder: String) -> [(name: String, path: String)] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: parentFolder) else { return [] }
        return entries.compactMap { name -> (String, String)? in
            guard !name.hasPrefix(".") else { return nil }
            let path = (parentFolder as NSString).appendingPathComponent(name)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else { return nil }
            return (name, path)
        }
        .sorted { $0.0.localizedCaseInsensitiveCompare($1.0) == .orderedAscending }
    }

    /// Ensures `<threadFolder>` and a starter `<threadFolder>/CONTEXT.md` exist without
    /// overwriting any existing files, returning the path to `CONTEXT.md`.
    @discardableResult
    static func ensureThreadFolder(at threadFolder: String, name: String, parentName: String) -> String {
        let fm = FileManager.default
        try? fm.createDirectory(atPath: threadFolder, withIntermediateDirectories: true)
        let ctx = threadContextFile(for: threadFolder)
        if !fm.fileExists(atPath: ctx) {
            let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
            let heading = cleanName.isEmpty ? URL(fileURLWithPath: threadFolder).lastPathComponent : cleanName
            let template = """
            # \(heading)

            Thread folder in **\(parentName)**.

            ## Overview
            - What this thread is about and its goals.

            ## Direction & Rules
            - Design, mechanics, or copy guardrails specific to \(heading).

            ## Key Files & Links
            - Pointers to code, assets, or related files.

            ## Status & Next Steps
            - Current state and open items.
            """
            fm.createFile(atPath: ctx, contents: Data(template.utf8))
        }
        return ctx
    }

    /// Makes design.md with a short starting outline if it isn't there. Never touches one
    /// that exists.
    func ensureDesignFile() {
        let fm = FileManager.default
        guard fm.fileExists(atPath: folder), !fm.fileExists(atPath: designFile) else { return }
        let template = """
        # \(name) design

        The design guide for this Studio. Every session in it reads this before visual work.
        Ask a session to fill it in or change it; sessions edit it only when you ask.

        ## Brand
        ## Color
        ## Typography
        ## Logos and imagery
        ## Layout
        ## Do and don't

        """
        fm.createFile(atPath: designFile, contents: Data(template.utf8))
    }
}
