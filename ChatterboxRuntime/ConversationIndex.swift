import Foundation

/// On-disk metadata & summary cache for `Conversations/*.json`, stored outside `Conversations/`
/// at `<data>/conversation-index.json` so older builds ignore it on rollback.
///
/// The chat files in `Conversations/` remain the sole source of truth. If this file is missing,
/// unreadable, or from another schema version, the service rebuilds it from disk.
struct ConversationIndex: Codable {
    static let currentSchema = 1
    static let filename = "conversation-index.json"

    var schema: Int = currentSchema
    var entries: [String: Entry] = [:]

    struct FileStamp: Equatable {
        var fileSize: Int64
        var modifiedMs: Int64
    }

    struct Entry: Codable {
        var id: UUID
        var fileSize: Int64
        var modifiedMs: Int64
        /// Full routing & startup metadata with `items = []` (never written to `Conversations/`).
        var metadata: ConversationRecord
        /// Precomputed list summary for navigation snapshots and Companion `/v1/chats`.
        var summary: SessionListSummary
        /// Total row count in `record.items` on disk.
        var totalCount: Int
        /// Count of `.user` rows in `record.items` (for `turnsPerDay` without loading history).
        var userTurnCount: Int? = nil
        /// Pending approval and question items (typically empty).
        var pendingItems: [DisplayItem]
        /// True if startup must load history to settle pending approvals, running tools/shell,
        /// streaming items, or leftover background tasks.
        var needsSettle: Bool

        var hasHostLinks: Bool {
            metadata.claudeHost != nil || metadata.codexHost != nil || metadata.geminiHost != nil
        }

        func matches(_ stamp: FileStamp) -> Bool {
            fileSize == stamp.fileSize && modifiedMs == stamp.modifiedMs
        }

        nonisolated static func make(from record: ConversationRecord, stamp: FileStamp, workingFolder: String? = nil) -> Entry {
            let items = record.items
            let pending = items.filter { ($0.kind == .approval || $0.kind == .questions) && $0.approvalState == .pending }
            let hasRunningToolOrShell = items.contains { ($0.kind == .tool || $0.kind == .shell) && $0.toolState == .running }
            let hasStreaming = items.contains { $0.phase == .streaming }
            let hasBackground = !(record.backgroundTasks ?? []).isEmpty
            let needsSettle = !pending.isEmpty || hasRunningToolOrShell || hasStreaming || hasBackground
            let folder = workingFolder ?? record.boundFolder ?? record.codex?.folder
            let summary = SessionListSummary.build(from: record, isRunning: false, workingFolder: folder)
            var userTurns = 0
            for idx in items.indices where items[idx].kind == .user { userTurns += 1 }
            return Entry(
                id: record.id,
                fileSize: stamp.fileSize,
                modifiedMs: stamp.modifiedMs,
                metadata: record.indexMetadata(),
                summary: summary,
                totalCount: items.count,
                userTurnCount: userTurns,
                pendingItems: pending,
                needsSettle: needsSettle
            )
        }
    }

    static func fileURL(in root: URL) -> URL {
        root.appendingPathComponent(filename)
    }

    /// Reads file size and millisecond mtime with a single `stat` call.
    nonisolated static func stamp(of url: URL) -> FileStamp? {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
              let size = values.fileSize,
              let date = values.contentModificationDate else { return nil }
        return FileStamp(fileSize: Int64(size), modifiedMs: Int64((date.timeIntervalSince1970 * 1000.0).rounded()))
    }

    /// Loads the index if present, readable, and matching `currentSchema`. Otherwise returns empty.
    static func load(from root: URL) -> ConversationIndex {
        let url = fileURL(in: root)
        guard FileManager.default.fileExists(atPath: url.path) else { return ConversationIndex() }
        do {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let loaded = try decoder.decode(ConversationIndex.self, from: Data(contentsOf: url))
            guard loaded.schema == currentSchema else { return ConversationIndex() }
            return loaded
        } catch {
            return ConversationIndex()
        }
    }

    /// Persists the index atomically outside `Conversations/`.
    static func save(_ index: ConversationIndex, to root: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(index)
        try data.write(to: fileURL(in: root), options: .atomic)
    }
}

/// Serializes all on-disk writes to `conversation-index.json` off the main thread so
/// synchronous flushes, background streaming flushes, and deletes stay strictly ordered.
final class ConversationIndexStore: @unchecked Sendable {
    private let queue = DispatchQueue(label: "chatterbox.runtime.index", qos: .utility)
    private let encoder: JSONEncoder = { let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; return e }()
    private let fileURL: URL
    private var index: ConversationIndex
    private var writePending = false
    private var scheduledWrite: DispatchWorkItem?
    private static let debounceInterval: TimeInterval = 15

    init(root: URL, initial: ConversationIndex) {
        self.fileURL = ConversationIndex.fileURL(in: root)
        self.index = initial
    }

    func upsert(_ entries: [ConversationIndex.Entry], sync: Bool) {
        guard !entries.isEmpty else { return }
        if sync {
            queue.sync {
                for entry in entries {
                    self.index.entries[entry.id.uuidString] = entry
                }
                self.flushLocked()
            }
        } else {
            queue.async {
                for entry in entries {
                    self.index.entries[entry.id.uuidString] = entry
                }
                self.writePending = true
                self.scheduleWriteLocked()
            }
        }
    }

    func remove(_ id: UUID) {
        queue.sync {
            if self.index.entries.removeValue(forKey: id.uuidString) != nil {
                self.flushLocked()
            }
        }
    }

    func saveNow() {
        queue.sync { self.flushLocked() }
    }

    func wait() {
        queue.sync {
            if self.writePending {
                self.flushLocked()
            }
        }
    }

    private func scheduleWriteLocked() {
        guard scheduledWrite == nil else { return }
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.scheduledWrite = nil
            if self.writePending {
                self.writePending = false
                self.writeLocked()
            }
        }
        scheduledWrite = item
        queue.asyncAfter(deadline: .now() + Self.debounceInterval, execute: item)
    }

    private func flushLocked() {
        scheduledWrite?.cancel()
        scheduledWrite = nil
        writePending = false
        writeLocked()
    }

    private func writeLocked() {
        do {
            let data = try encoder.encode(index)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            DispatchQueue.main.async {
                RuntimeHooks.note("Conversation index save failed: \(error.localizedDescription)")
            }
        }
    }
}

extension SessionListSummary {
    /// Builds the bounded navigation summary for a loaded `ConversationRecord` (used both when
    /// building `ConversationIndex` entries and when computing live `navigationSnapshot`s).
    nonisolated static func build(from record: ConversationRecord, isRunning: Bool, workingFolder: String?) -> SessionListSummary {
        let items = record.items
        func preview(_ item: DisplayItem?) -> String? {
            item.flatMap { ChatSession.firstSentence(of: String($0.text.prefix(4000)), limit: 320) }
        }
        let reply = items.last { $0.kind == .assistant && $0.phase == .final && !$0.text.isEmpty }
        let latest = items.last { $0.kind == .assistant || $0.kind == .user }
        let fm = FileManager.default
        func usable(_ url: URL) -> Bool {
            (MediaKind.isStillImage(url.path) || url.pathExtension.lowercased() == "gif") && fm.fileExists(atPath: url.path)
        }
        var image: URL?
        var imageRow: DisplayItem?
        for item in items.suffix(300).reversed() {
            let found: URL?
            switch item.kind {
            case .image, .user:
                found = item.attachments?.map(\.url).last(where: usable)
            case .assistant where item.phase == .final:
                found = (ChatSession.referencedImages(in: item.text, folder: workingFolder)
                         + ChatSession.madeFiles(item, folder: workingFolder).images).last(where: usable)
            default:
                found = nil
            }
            if let found {
                image = found
                imageRow = item
                break
            }
        }
        let pending = items.filter { ($0.kind == .approval || $0.kind == .questions) && $0.approvalState == .pending }
        let action: String?
        if let waiting = pending.last {
            action = waiting.kind == .questions ? "Has a question for you" : "Waiting for your approval"
        } else if isRunning {
            switch items.last?.kind {
            case .tool?: action = items.last.map { String($0.text.prefix(320)) }
            case .thought?: action = "Thinking\u{2026}"
            case .assistant?: action = "Writing a reply\u{2026}"
            default: action = "Working\u{2026}"
            }
        } else {
            action = preview(reply)
        }
        var msgCount = 0
        for idx in items.indices where items[idx].kind == .user || items[idx].kind == .assistant {
            msgCount += 1
        }
        return SessionListSummary(
            preview: preview(latest),
            reply: preview(reply),
            action: action,
            lastNotice: items.last.flatMap { $0.kind == .notice ? String($0.text.prefix(320)) : nil },
            messageCount: msgCount,
            thumbnailPath: image?.path,
            imageDate: imageRow?.timestamp
        )
    }
}
