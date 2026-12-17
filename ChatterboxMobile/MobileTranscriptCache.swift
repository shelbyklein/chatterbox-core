import Foundation

extension Companion.ChatDetail {
    /// A sent prompt starts a turn. Tool calls, commentary and attachments stay
    /// with it. Queued prompts and unanswered requests must remain actionable.
    func keepingRecentTurns(_ count: Int = MobileTranscriptCache.turnLimit) -> Self {
        var remaining = count
        var start = items.startIndex
        for i in items.indices.reversed() where items[i].kind == .user && !items[i].isQueued {
            remaining -= 1
            if remaining == 0 { start = i; break }
        }
        // A truncated or automated transcript can begin with replies without
        // matching user rows. Bound that prefix by completed replies as well.
        if remaining > 0 {
            let firstPrompt = items.firstIndex { $0.kind == .user && !$0.isQueued } ?? items.endIndex
            for i in items[..<firstPrompt].indices.reversed() where items[i].kind == .assistant && !items[i].isCommentary {
                if remaining == 0 { start = i + 1; break }
                remaining -= 1
            }
        }
        guard start > items.startIndex else { return self }
        var recent = self
        recent.items = items[..<start].filter { $0.isQueued || $0.isPending }
        recent.items.append(contentsOf: items[start...])
        recent.earlierCount += items.count - recent.items.count
        return recent
    }
}

/// The last two turns of each chat this phone loaded, so opening one shows its text at once
/// while the Mac's copy loads, and the last chat list, so they can be found without the Mac.
/// The 30 most recent transcripts, in Caches; cleared when the phone disconnects.
struct MobileTranscriptCache: Sendable {
    let hostID: UUID?
    init(hostID: UUID? = nil) { self.hostID = hostID }

    static let limit = 30
    static let turnLimit = 2
    private static let queue = DispatchQueue(label: "mobile.transcript-cache", qos: .utility)
    private var directory: URL {
        guard let hostID else { return Self.original }
        return Self.original.deletingLastPathComponent()
            .appendingPathComponent(hostID.uuidString).appendingPathComponent("Transcripts")
    }
    private static var original: URL {
        #if DEBUG
        if let test = ProcessInfo.processInfo.environment["CHATTERBOX_TEST_TRANSCRIPT_CACHE"] { return URL(fileURLWithPath: test, isDirectory: true) }
        #endif
        return FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Transcripts", isDirectory: true)
    }
    private func file(_ id: UUID) -> URL { directory.appendingPathComponent(id.uuidString + ".json") }
    /// Beside the transcripts, so it never counts against their limit.
    private var listFile: URL { directory.deletingLastPathComponent().appendingPathComponent("Transcripts-chats.json") }
    private var hubsFile: URL { directory.deletingLastPathComponent().appendingPathComponent("Transcripts-hubs.json") }

    func loadList() -> Companion.ChatList? {
        guard let data = try? Data(contentsOf: listFile) else { return nil }
        return try? Companion.decoder.decode(Companion.ChatList.self, from: data)
    }

    func saveList(_ list: Companion.ChatList) {
        let url = listFile
        Self.queue.async {
            guard let data = try? Companion.makeEncoder().encode(list) else { return }
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
    }

    func loadHubs() -> Companion.HubList? {
        guard let data = try? Data(contentsOf: hubsFile) else { return nil }
        return try? Companion.decoder.decode(Companion.HubList.self, from: data)
    }

    func saveHubs(_ list: Companion.HubList) {
        let url = hubsFile
        Self.queue.async {
            guard let data = try? Companion.makeEncoder().encode(list) else { return }
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
    }

    func load(_ id: UUID) -> Companion.ChatDetail? {
        guard let data = try? Data(contentsOf: file(id)) else { return nil }
        return try? Companion.decoder.decode(Companion.ChatDetail.self, from: data).keepingRecentTurns()
    }

    /// Shrink pre-update copies on the cache queue, including chats that are never reopened.
    func compactExistingTranscripts() {
        let folder = directory
        Self.queue.async {
            let fm = FileManager.default
            let marker = folder.appendingPathComponent(".two-turns")
            guard !fm.fileExists(atPath: marker.path),
                  let files = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
            var finished = true
            let decoder = Companion.makeDecoder()
            let encoder = Companion.makeEncoder()
            for url in files where url.pathExtension == "json" && UUID(uuidString: url.deletingPathExtension().lastPathComponent) != nil {
                do {
                    let old = try decoder.decode(Companion.ChatDetail.self, from: Data(contentsOf: url))
                    let recent = old.keepingRecentTurns()
                    guard old.items.count != recent.items.count else { continue }
                    let date = try url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
                    try encoder.encode(recent).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                    if let date { try fm.setAttributes([.modificationDate: date], ofItemAtPath: url.path) }
                } catch { finished = false }
            }
            if finished { try? Data().write(to: marker, options: .atomic) }
        }
    }

    func save(_ detail: Companion.ChatDetail) {
        let dir = directory
        let url = file(detail.summary.id)
        Self.queue.async {
            guard let data = try? Companion.makeEncoder().encode(detail.keepingRecentTurns()) else { return }
            let fm = FileManager.default
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            // Newest first; past the limit, the oldest go.
            let files = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey], options: .skipsHiddenFiles)) ?? []
            guard files.count > Self.limit else { return }
            let dated = files.map { ($0, (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) }
            for (old, _) in dated.sorted(by: { $0.1 > $1.1 }).dropFirst(Self.limit) { try? fm.removeItem(at: old) }
        }
    }

    func clear() {
        let list = listFile
        let hubs = hubsFile
        Self.queue.async {
            try? FileManager.default.removeItem(at: directory)
            try? FileManager.default.removeItem(at: list)
            try? FileManager.default.removeItem(at: hubs)
        }
    }

    /// Waits for saves and clears already queued (tests).
    static func flush() { queue.sync {} }
}
