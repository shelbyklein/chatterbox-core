import Foundation

/// A superficial sidebar category for grouping standalone Chats visually.
/// Categories never inject prompts, create subfolders, or move a chat's disk folder.
struct ChatCategory: Codable, Identifiable, Equatable, Hashable {
    var id = UUID()
    var name: String
    /// Optional hex color accent (e.g. "#60a5fa").
    var colorHex: String? = nil
    /// Display order in the Chats sidebar (lower comes first).
    var sortOrder: Int = 0
    /// Optional manual chat order inside this category; chats not listed sort by the active sidebar sort.
    var chatOrder: [UUID] = []

    static let defaultPalette: [String] = [
        "#60A5FA", // blue
        "#34D399", // emerald
        "#F472B6", // pink
        "#FBBF24", // amber
        "#A78BFA", // violet
        "#FB7185", // rose
        "#2DD4BF", // teal
        "#94A3B8", // slate
    ]

    init(
        id: UUID = UUID(),
        name: String,
        colorHex: String? = nil,
        sortOrder: Int = 0,
        chatOrder: [UUID] = []
    ) {
        self.id = id
        self.name = name
        self.colorHex = colorHex
        self.sortOrder = sortOrder
        self.chatOrder = chatOrder
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decode(String.self, forKey: .name)
        colorHex = try c.decodeIfPresent(String.self, forKey: .colorHex)
        sortOrder = try c.decodeIfPresent(Int.self, forKey: .sortOrder) ?? 0
        chatOrder = try c.decodeIfPresent([UUID].self, forKey: .chatOrder) ?? []
    }
}

/// Persisted Chat category list and optional per-group manual chat ordering (`ChatCategories.json`).
struct ChatCategoryConfig: Codable, Equatable {
    var categories: [ChatCategory] = []
    /// Optional manual chat order for the Uncategorized section.
    var uncategorizedOrder: [UUID] = []

    init(categories: [ChatCategory] = [], uncategorizedOrder: [UUID] = []) {
        self.categories = categories
        self.uncategorizedOrder = uncategorizedOrder
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        categories = try c.decodeIfPresent([ChatCategory].self, forKey: .categories) ?? []
        uncategorizedOrder = try c.decodeIfPresent([UUID].self, forKey: .uncategorizedOrder) ?? []
    }

    var orderedCategories: [ChatCategory] {
        categories.sorted {
            if $0.sortOrder != $1.sortOrder { return $0.sortOrder < $1.sortOrder }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    func category(_ id: UUID?) -> ChatCategory? {
        guard let id else { return nil }
        return categories.first { $0.id == id }
    }

    func chatOrder(for categoryID: UUID?) -> [UUID] {
        guard let categoryID else { return uncategorizedOrder }
        return categories.first { $0.id == categoryID }?.chatOrder ?? []
    }

    mutating func setChatOrder(_ order: [UUID], for categoryID: UUID?) {
        // Deduplicate while preserving order.
        var seen = Set<UUID>()
        let unique = order.filter { seen.insert($0).inserted }
        guard let categoryID else {
            uncategorizedOrder = unique
            return
        }
        guard let idx = categories.firstIndex(where: { $0.id == categoryID }) else { return }
        categories[idx].chatOrder = unique
    }

    mutating func removeChatFromAllOrders(_ chatID: UUID) {
        uncategorizedOrder.removeAll { $0 == chatID }
        for i in categories.indices {
            categories[i].chatOrder.removeAll { $0 == chatID }
        }
    }

    /// Reorders categories by moving `sourceID` to `targetID`'s slot and renumbering `sortOrder`.
    @discardableResult
    mutating func moveCategory(from sourceID: UUID, to targetID: UUID) -> Bool {
        guard sourceID != targetID else { return false }
        var list = orderedCategories
        guard let fromIdx = list.firstIndex(where: { $0.id == sourceID }),
              let toIdx = list.firstIndex(where: { $0.id == targetID }) else { return false }
        let moved = list.remove(at: fromIdx)
        list.insert(moved, at: toIdx)
        for i in list.indices { list[i].sortOrder = i }
        categories = list
        return true
    }

    /// Records a manual drag reorder of `chatID` into `categoryID` (before `targetChatID`, or at the end if nil).
    /// `currentGroupIDs` is the currently rendered order of chats in the destination group.
    mutating func reorderChat(_ chatID: UUID, in categoryID: UUID?, before targetChatID: UUID?, currentGroupIDs: [UUID]) {
        removeChatFromAllOrders(chatID)
        var list = currentGroupIDs.filter { $0 != chatID }
        if let targetChatID, let idx = list.firstIndex(of: targetChatID) {
            list.insert(chatID, at: idx)
        } else {
            list.append(chatID)
        }
        setChatOrder(list, for: categoryID)
    }
}

/// Reads and writes `ChatCategories.json` in Chatterbox's data directory.
enum ChatCategories {
    static let fileName = "ChatCategories.json"

    static func fileURL(in root: URL = RuntimePaths.data) -> URL {
        root.appendingPathComponent(fileName)
    }

    static func load(from root: URL = RuntimePaths.data) -> ChatCategoryConfig {
        let url = fileURL(in: root)
        guard let data = try? Data(contentsOf: url) else { return ChatCategoryConfig() }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(ChatCategoryConfig.self, from: data)) ?? ChatCategoryConfig()
    }

    static func save(_ config: ChatCategoryConfig, to root: URL = RuntimePaths.data) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(config).write(to: fileURL(in: root), options: .atomic)
    }
}

/// Creates tidy, flat per-thread folders under `~/Chatterbox/Chats/<YYYY-MM-DD-slug>/`
/// for standalone Chats on their first message. Never creates a `CONTEXT.md`.
enum ChatFolders {
    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    /// Builds a readable folder slug from a chat's title (if user-named) or opening prompt.
    static func slug(title: String, firstMessage: String, id: UUID) -> String {
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let source: String
        if !cleanTitle.isEmpty, cleanTitle.caseInsensitiveCompare("New chat") != .orderedSame {
            source = cleanTitle
        } else {
            let words = firstMessage
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .split(whereSeparator: { $0.isWhitespace || $0.isNewline })
                .prefix(6)
                .joined(separator: " ")
            source = words
        }
        let slugged = normalizeSlug(source)
        if !slugged.isEmpty { return slugged }
        return "chat-" + String(id.uuidString.prefix(8)).lowercased()
    }

    static func normalizeSlug(_ raw: String) -> String {
        let lowered = raw.lowercased()
        var out = ""
        var lastHyphen = false
        for scalar in lowered.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                out.unicodeScalars.append(scalar)
                lastHyphen = false
            } else if !lastHyphen, !out.isEmpty {
                out.append("-")
                lastHyphen = true
            }
            if out.count >= 48 { break }
        }
        while out.hasSuffix("-") { out.removeLast() }
        return out
    }

    /// Creates a unique folder `<root>/<YYYY-MM-DD>-<slug>/` on disk and returns its normalized path.
    @discardableResult
    static func createFolder(
        title: String,
        firstMessage: String,
        id: UUID,
        date: Date = Date(),
        in root: URL = RuntimePaths.chatsDirectory
    ) -> String? {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
        } catch {
            return nil
        }
        let prefix = dateFormatter.string(from: date)
        let baseName = "\(prefix)-\(slug(title: title, firstMessage: firstMessage, id: id))"
        var candidate = root.appendingPathComponent(baseName, isDirectory: true)
        var suffix = 2
        while fm.fileExists(atPath: candidate.path) {
            candidate = root.appendingPathComponent("\(baseName)-\(suffix)", isDirectory: true)
            suffix += 1
        }
        do {
            try fm.createDirectory(at: candidate, withIntermediateDirectories: true)
            return RuntimePaths.normalize(candidate.path)
        } catch {
            return nil
        }
    }
}
