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
    /// When true, threads in this Studio are treated as Subspaces (each with its own subfolder
    /// and `CONTEXT.md` inside `folder`, e.g. one Subspace per game in PlayCase Arcade).
    /// Optional so older Studios.json files decode untouched.
    var subspacesEnabled: Bool? = nil

    var usesSubspaces: Bool { subspacesEnabled == true }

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
    /// and any bound Subspace folder.
    var noteKey: String { noteKey(subspaceFolder: nil) }

    func noteKey(subspaceFolder: String?) -> String {
        let base = trimmedInstructions + "\u{0}design.md"
        guard let subspaceFolder, !subspaceFolder.isEmpty else { return base }
        return base + "\u{0}subspace:" + RuntimePaths.normalize(subspaceFolder)
    }

    /// Normalizes a Subspace name into a clean folder slug (`"Banner Fall"` -> `"banner-fall"`).
    static func subspaceSlug(from raw: String) -> String {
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
        return out.isEmpty ? "subspace" : out
    }

    /// Returns `<subspaceFolder>/CONTEXT.md`.
    static func subspaceContextFile(for subspaceFolder: String) -> String {
        (subspaceFolder as NSString).appendingPathComponent("CONTEXT.md")
    }

    /// Existing non-hidden subfolders directly inside this Studio (sorted alphabetically),
    /// useful for attaching a thread to an existing Subspace (e.g. `banner-fall`, `fathom`).
    func existingSubspaceFolders() -> [(name: String, path: String)] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: folder) else { return [] }
        return entries.compactMap { name -> (String, String)? in
            guard !name.hasPrefix(".") else { return nil }
            let path = (folder as NSString).appendingPathComponent(name)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else { return nil }
            return (name, path)
        }
        .sorted { $0.0.localizedCaseInsensitiveCompare($1.0) == .orderedAscending }
    }

    /// Ensures `<subspaceFolder>` and a starter `<subspaceFolder>/CONTEXT.md` exist without
    /// overwriting any existing files, returning the path to `CONTEXT.md`.
    @discardableResult
    static func ensureSubspace(at subspaceFolder: String, name: String, studioName: String) -> String {
        let fm = FileManager.default
        try? fm.createDirectory(atPath: subspaceFolder, withIntermediateDirectories: true)
        let ctx = subspaceContextFile(for: subspaceFolder)
        if !fm.fileExists(atPath: ctx) {
            let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
            let heading = cleanName.isEmpty ? URL(fileURLWithPath: subspaceFolder).lastPathComponent : cleanName
            let template = """
            # \(heading)

            Subspace in **\(studioName)**.

            ## Overview
            - What this Subspace is about and its goals.

            ## Direction & Rules
            - Design, mechanics, or copy guardrails specific to \(heading).

            ## Key Files & Links
            - Pointers to code, assets, or related repos.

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
