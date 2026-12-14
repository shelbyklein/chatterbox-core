import Foundation

/// Each package becomes visible when the conversation file moves into it. Moving it
/// back consumes that deletion. Never move or unlink shared attachments or project files.
struct RecentlyDeletedStore {
    typealias Entry = Companion.DeletedThread
    static let retention: TimeInterval = 30 * 24 * 60 * 60
    let root: URL
    private let files = FileManager.default
    private var folder: URL { root.appendingPathComponent("Recently Deleted", isDirectory: true) }
    private func package(_ id: UUID) -> URL { folder.appendingPathComponent(id.uuidString, isDirectory: true) }
    private func conversation(_ id: UUID) -> URL { root.appendingPathComponent("Conversations/\(id.uuidString).json") }

    private func write<T: Encodable>(_ value: T, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(value).write(to: url, options: .atomic)
    }

    private func read<T: Decodable>(_ type: T.Type, from url: URL) throws -> T {
        guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw RuntimeFailure("The saved file is unavailable.")
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(type, from: Data(contentsOf: url))
    }

    func move(_ record: ConversationRecord, draft: RuntimeDraft, now: Date = Date()) throws {
        guard !record.isMainChatterboxThread else { throw RuntimeFailure("The main Chatterbox thread can't be deleted.") }
        let entry = Entry(id: UUID(), chatID: record.id, title: record.title, deletedAt: now,
                          expiresAt: now.addingTimeInterval(Self.retention), wasArchived: record.archivedAt != nil)
        let dir = package(entry.id)
        try files.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        do {
            try write(entry, to: dir.appendingPathComponent("info.json"))
            try write(draft, to: dir.appendingPathComponent("draft.json"))
            // Include unsaved edits. If the move fails the active file is still intact.
            let source = conversation(record.id)
            try write(record, to: source)
            try files.moveItem(at: source, to: dir.appendingPathComponent("conversation.json"))
        } catch {
            try? files.removeItem(at: dir)
            throw error
        }
    }

    private func info(_ id: UUID) throws -> Entry {
        let dir = package(id)
        guard try dir.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]).isDirectory == true,
              try dir.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true,
              try dir.appendingPathComponent("conversation.json").resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
        else { throw RuntimeFailure("This thread is no longer in Recently Deleted.") }
        let entry = try read(Entry.self, from: dir.appendingPathComponent("info.json"))
        guard entry.id == id else { throw RuntimeFailure("This entry couldn't be verified.") }
        return entry
    }

    func list(now: Date = Date()) throws -> [Entry] {
        guard files.fileExists(atPath: folder.path) else { return [] }
        let ids = try files.contentsOfDirectory(atPath: folder.path).compactMap(UUID.init(uuidString:))
        return ids.compactMap { id -> Entry? in
            guard let entry = try? info(id) else { return nil }
            if entry.expiresAt <= now {
                try? files.removeItem(at: package(id))
                return nil
            }
            return entry
        }.sorted { $0.deletedAt > $1.deletedAt }
    }

    func purge(_ id: UUID) throws {
        _ = try info(id)
        try files.removeItem(at: package(id))
    }

    @MainActor
    func restore(_ id: UUID, among sessions: [ChatSession], now: Date = Date()) throws -> (ConversationRecord, RuntimeDraft) {
        let entry = try info(id)
        guard entry.expiresAt > now else { throw RuntimeFailure("The recovery period has ended.") }
        let dir = package(id)
        let source = dir.appendingPathComponent("conversation.json")
        var record = try read(ConversationRecord.self, from: source)
        let draft = try read(RuntimeDraft.self, from: dir.appendingPathComponent("draft.json"))
        guard record.id == entry.chatID, !record.isMainChatterboxThread,
              !sessions.contains(where: { $0.id == entry.chatID }) else {
            throw RuntimeFailure("This thread can't be restored over an existing conversation.")
        }
        if let path = record.projectFolder ?? record.convertedProjectFolder,
           sessions.contains(where: { ($0.record.projectFolder ?? $0.record.convertedProjectFolder).map(RuntimePaths.normalize) == RuntimePaths.normalize(path) }) {
            throw RuntimeFailure("Another thread already owns this project folder.")
        }
        // A restored transcript must never reconnect to an old agent or send queued work.
        record.claudeHost = nil
        record.codexHost = nil
        record.geminiHost = nil
        record.turnStartedAt = nil
        record.workPendingSince = nil
        record.pressureHold = nil
        record.pendingAutomaticMessages = nil
        record.autoResumeQueued = nil
        for index in record.items.indices where record.items[index].sendNext == true {
            record.items[index].sendNext = nil
        }
        let session = ChatSession(record: record)
        _ = session.settleInterruptedWork()
        try write(session.record, to: source)
        try files.moveItem(at: source, to: conversation(record.id))
        try? files.removeItem(at: dir)
        return (session.record, draft)
    }
}
