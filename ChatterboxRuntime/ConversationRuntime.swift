import Foundation
import Darwin

/// A lock covers the entire writer lifetime, not just each individual JSON write.
final class RuntimeOwnership {
    private let fd: Int32
    init(root: URL) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // Close-on-exec: a process the writer starts must never carry its lock.
        fd = open(root.appendingPathComponent("runtime.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw RuntimeFailure("Cannot open conversation ownership lock") }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { close(fd); throw RuntimeFailure("Conversation storage already has an active writer") }
    }
    deinit { flock(fd, LOCK_UN); close(fd) }
}
struct RuntimeFailure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct RuntimeEvent: Codable {
    var sequence: Int
    var chatID: UUID?
    var revision: Int
    var kind: String
    var date: Date = Date()
    var payload:JSON? = nil
}
/// Lightweight index of a prompt/response turn in a session, sent with paged `get` replies
/// so the UI can show turn-shortcut dots and jump back to any earlier turn before loading it.
struct RuntimeTurnSummary: Codable, Identifiable, Hashable {
    var id: UUID
    var index: Int
    var preview: String
    var timestamp: Date?

    /// Every non-queued, non-automatic user prompt starts a turn (plus the first non-thought item
    /// at the start of the chat when `includeLeadingNonUser` is true and the chat opens with
    /// non-user content before its first prompt).
    static func turns(in items: [DisplayItem], includeLeadingNonUser: Bool = true) -> [RuntimeTurnSummary] {
        var result: [RuntimeTurnSummary] = []
        var sawTurn = !includeLeadingNonUser
        for (index, item) in items.enumerated() {
            if item.kind == .user && item.queued != true && item.automatic != true {
                result.append(RuntimeTurnSummary(
                    id: item.id,
                    index: index,
                    preview: previewText(for: item),
                    timestamp: item.timestamp
                ))
                sawTurn = true
            } else if !sawTurn, item.kind != .thought, !(item.kind == .user && item.queued == true) {
                result.append(RuntimeTurnSummary(
                    id: item.id,
                    index: index,
                    preview: previewText(for: item),
                    timestamp: item.timestamp
                ))
                sawTurn = true
            }
        }
        return result
    }

    static func previewText(for item: DisplayItem) -> String {
        var result = ""
        result.reserveCapacity(94)
        var count = 0
        var pendingSpace = false
        var truncated = false
        for ch in item.text {
            if ch.isWhitespace || ch.isNewline {
                if count > 0 { pendingSpace = true }
                continue
            }
            if pendingSpace {
                if count == 90 { truncated = true; break }
                result.append(" ")
                count += 1
                pendingSpace = false
            }
            if count == 90 { truncated = true; break }
            result.append(ch)
            count += 1
        }
        if count > 0 {
            return truncated ? result + "…" : result
        }
        if let names = item.attachments?.map(\.name), !names.isEmpty {
            return names.joined(separator: ", ")
        }
        return item.kind == .user ? "Prompt" : "Reply"
    }
}

struct RuntimeChatState: Codable {
    var record: ConversationRecord
    var running: Bool
    var revision: Int
    var draft: RuntimeDraft? = nil
    var totalCount: Int? = nil
    var pendingItems:[DisplayItem]? = nil
    var queuedItems:[DisplayItem]? = nil
    var summary: SessionListSummary? = nil
    var summaryOnly: Bool? = nil
    var historyStart: Int? = nil
    var turns: [RuntimeTurnSummary]? = nil
}
struct RuntimeState: Codable {
    var schema = 1
    var sequence = 0
    var events: [RuntimeEvent] = []
    var commands: [String: CommandReceipt] = [:]
    var revisions: [String:Int] = [:]
    var draftByChat: [String: RuntimeDraft] = [:]
    /// When each chat's newest reply was last viewed (Mac or phone), pruned to 30 days.
    var seenByChat: [String: Date]? = nil
}
struct RuntimeDraft: Codable { var text: String; var attachments: [Attachment] }
struct CommandReceipt: Codable {
    var operation: String
    var fingerprint: String
    var result: JSON?
    var state: String
    var date = Date()
}

/// The provider bridges are the same ChatSession code used by the legacy UI.
/// Only this owner saves records and acknowledges provider replay offsets.
@MainActor final class ConversationRuntime {
    private(set) var sessions: [ChatSession] = []
    private(set) var studios: [Studio] = []
    private(set) var hubs: [Hub] = []
    /// Hubs.json as last read or written here, to notice when the workspace sync rewrites it.
    private var hubsOnDisk: Data?
    private(set) var chatCategories = ChatCategoryConfig()
    private(set) var state: RuntimeState
    /// How many `Conversations/*.json` files were decoded during `init` (0 on a warm indexed start).
    private(set) var startupDecodedCount = 0
    /// Total on-demand history loads performed since `init`.
    private(set) var historyLoadCount = 0
    /// Sessions currently holding their full `items` transcript in memory.
    var loadedHistoryCount: Int { sessions.reduce(0) { $0 + ($1.historyLoaded ? 1 : 0) } }
    var onEvent: ((RuntimeEvent) -> Void)?
    /// Each automatic save's main-thread time: preparing the copies, and all of it (the benchmark).
    var onFlushTimed: ((_ take: TimeInterval, _ total: TimeInterval) -> Void)?
    private let ownership: RuntimeOwnership
    private let root: URL
    private let indexStore: ConversationIndexStore
    private var dirty: Set<UUID> = []
    private var stateDirty = false
    /// Coalesced per-session progress broadcasts (one timer serves all concurrently streaming chats).
    private var progressPending: Set<UUID> = []
    private var progressTimerArmed = false
    private var nonStreamFlushScheduled = false
    /// Keep the 20 most recently accessed loaded histories warm in RAM; evict older idle ones.
    var historyHotLimit = 20
    var historyEvictIdleInterval: TimeInterval = 1800
    private var agentIdleSince: [UUID: Date] = [:]
    private var codexThreadIdleSince: [String: Date] = [:]
    private var codexThreadCleanup: Set<String> = []
    /// Per machine ("" is this Mac).
    private var codexIdleSince: [String: Date] = [:]
    /// Keep warm briefly for follow-up messages, then release tool servers even for attached chats.
    private let agentIdleTimeout: TimeInterval = 120
    private var idleSweepStarted = false
    private var wasRunning: [UUID:Bool] = [:]
    /// Each chat's approval and question cards still waiting on the user.
    private var pendingByChat: [UUID: Set<UUID>] = [:]
    private var navigationSnapshots: [UUID: RuntimeChatState] = [:]
    /// The same, ready to send: encoding all of them for each list took tens of milliseconds.
    private var navigationJSON: [UUID: (revision: Int, json: JSON)] = [:]
    private let encoder: JSONEncoder = { let e=JSONEncoder();e.dateEncodingStrategy = .iso8601;return e }()
    private let decoder: JSONDecoder = { let d=JSONDecoder();d.dateDecodingStrategy = .iso8601;return d }()

    init(root: URL = RuntimePaths.data) throws {
        self.root = root
        ownership = try RuntimeOwnership(root: root)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Conversations"), withIntermediateDirectories: true)
        let stateFile = root.appendingPathComponent("runtime-state.json")
        if FileManager.default.fileExists(atPath: stateFile.path) {
            state = try decoder.decode(RuntimeState.self, from: Data(contentsOf: stateFile))
            guard state.schema == 1 else { throw RuntimeFailure("Unsupported runtime storage version") }
        } else { state = RuntimeState() }
        // A receipt interrupted around dispatch must remain explicit, never be sent twice.
        for key in state.commands.keys where state.commands[key]?.state == "dispatching" {
            state.commands[key]?.state = "delivery_uncertain"
        }
        let initDecoder = self.decoder
        studios = (try? Data(contentsOf: root.appendingPathComponent("Studios.json"))).flatMap { try? initDecoder.decode([Studio].self, from: $0) } ?? []
        hubsOnDisk = try? Data(contentsOf: root.appendingPathComponent("Hubs.json"))
        hubs = hubsOnDisk.flatMap(Hubs.decode) ?? []
        chatCategories = ChatCategories.load(from: root)
        let folder = root.appendingPathComponent("Conversations")
        let files = try FileManager.default.contentsOfDirectory(
            at: folder,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey]
        ).filter { $0.pathExtension == "json" }

        var index = ConversationIndex.load(from: root)
        var indexChanged = !FileManager.default.fileExists(atPath: ConversationIndex.fileURL(in: root).path)
        var seenKeys = Set<String>()
        var freshEntries: [ConversationIndex.Entry] = []
        var toDecode: [(url: URL, stamp: ConversationIndex.FileStamp?)] = []
        for fileURL in files {
            let key = fileURL.deletingPathExtension().lastPathComponent
            seenKeys.insert(key)
            let stamp = ConversationIndex.stamp(of: fileURL)
            if let entry = index.entries[key], let stamp, entry.matches(stamp), entry.id.uuidString == key {
                freshEntries.append(entry)
            } else {
                toDecode.append((fileURL, stamp))
            }
        }
        startupDecodedCount = toDecode.count

        // Prune index entries whose chat files were deleted while the service was stopped.
        let staleKeys = index.entries.keys.filter { !seenKeys.contains($0) }
        if !staleKeys.isEmpty {
            for key in staleKeys { index.entries.removeValue(forKey: key) }
            indexChanged = true
        }

        // Decode only missing or stale conversation files, across cores when there are many.
        let defaultCodexFolder = AppPreferences.defaults.string(forKey: "codexFolder") ?? NSHomeDirectory()
        let decodedPairs: [(ConversationRecord, ConversationIndex.Entry)]
        if toDecode.count <= 8 {
            decodedPairs = try toDecode.map { item in
                let record = try initDecoder.decode(ConversationRecord.self, from: Data(contentsOf: item.url))
                let stamp = item.stamp ?? ConversationIndex.stamp(of: item.url) ?? ConversationIndex.FileStamp(fileSize: 0, modifiedMs: 0)
                let wf = record.boundFolder ?? record.codex?.folder ?? defaultCodexFolder
                return (record, ConversationIndex.Entry.make(from: record, stamp: stamp, workingFolder: wf))
            }
        } else {
            final class DecodeResults: @unchecked Sendable {
                var results: [(ConversationRecord, ConversationIndex.Entry)?]
                var firstError: Error?
                let lock = NSLock()
                init(count: Int) { results = Array(repeating: nil, count: count) }
            }
            let box = DecodeResults(count: toDecode.count)
            DispatchQueue.concurrentPerform(iterations: toDecode.count) { idx in
                if box.lock.withLock({ box.firstError != nil }) { return }
                do {
                    let localDecoder = JSONDecoder()
                    localDecoder.dateDecodingStrategy = .iso8601
                    let item = toDecode[idx]
                    let record = try localDecoder.decode(ConversationRecord.self, from: Data(contentsOf: item.url))
                    let stamp = item.stamp ?? ConversationIndex.stamp(of: item.url) ?? ConversationIndex.FileStamp(fileSize: 0, modifiedMs: 0)
                    let wf = record.boundFolder ?? record.codex?.folder ?? defaultCodexFolder
                    let entry = ConversationIndex.Entry.make(from: record, stamp: stamp, workingFolder: wf)
                    box.lock.withLock { box.results[idx] = (record, entry) }
                } catch {
                    box.lock.withLock { if box.firstError == nil { box.firstError = error } }
                }
            }
            if let error = box.firstError { throw error }
            decodedPairs = box.results.compactMap { $0 }
        }

        var adopted = Set<UUID>()
        for entry in freshEntries {
            let session = ChatSession(
                indexedMetadata: entry.metadata,
                summary: entry.summary,
                totalCount: entry.totalCount,
                userTurnCount: entry.userTurnCount,
                pendingItems: entry.pendingItems,
                needsSettle: entry.needsSettle
            )
            session.awaitingHostResume = entry.hasHostLinks
            if let draft = state.draftByChat[session.id.uuidString] { session.draft = draft.text; session.draftAttachments = draft.attachments }
            sessions.append(session)
        }
        for (var record, entry) in decodedPairs {
            let wasAdopted = record.adoptAsSidequestIfAutomationRun()
            if wasAdopted { adopted.insert(record.id) }
            index.entries[record.id.uuidString] = entry
            indexChanged = true
            let session: ChatSession
            if wasAdopted || entry.hasHostLinks || entry.needsSettle {
                session = ChatSession(record: record, settleShells: false)
                session.indexNeedsSettle = entry.needsSettle
                session.awaitingHostResume = session.hasHostLinks
            } else {
                session = ChatSession(
                    indexedMetadata: entry.metadata,
                    summary: entry.summary,
                    totalCount: entry.totalCount,
                    userTurnCount: entry.userTurnCount,
                    pendingItems: entry.pendingItems,
                    needsSettle: false
                )
            }
            if let draft = state.draftByChat[session.id.uuidString] { session.draft = draft.text; session.draftAttachments = draft.attachments }
            sessions.append(session)
        }
        sessions.sort { $0.record.updatedAt > $1.record.updatedAt }
        indexStore = ConversationIndexStore(root: root, initial: index)
        if indexChanged { indexStore.saveNow() }
        ChatSession.studioLookup = { [weak self] id in self?.studios.first { $0.id == id } }
        Hubs.lookup = { [weak self] in self?.hubs ?? [] }
        SpaceMain.sessions = { [weak self] in self?.sessions ?? [] }
        for session in sessions {
            attach(session)
            wasRunning[session.id] = session.isRunning
            pendingByChat[session.id] = Set(session.pendingRequests.map(\.id))
        }
        // Older automation runs, now sidequests, are saved as such.
        dirty.formUnion(adopted)
        try encoder.encode(["schema":1,"owner":"chatterboxd"] as JSON).write(to: root.appendingPathComponent("runtime-owner.json"), options: .atomic)
        try persistState()
        // Save chat records before acknowledging the shared stream's replay offset.
        for codex in CodexAppServer.all {
            codex.onThreadLifecycleChange = { [weak self] in
                do { try self?.flush() } catch { RuntimeHooks.note("Runtime save failed: \(error.localizedDescription)") }
            }
        }
    }
    /// Whether the first reattachment to the background host has finished (`health` reports
    /// "starting" until then). The service listens before it, so a slow host can't keep it silent.
    private(set) var hostsResumed = false
    private var codexResumed = false
    private var resumeRetry = 0
    private var resumeRetryScheduled = false

    /// Settles chats with no reply in a host, from a run that can't be continued. Needs no host,
    /// so it's done before the service listens and nothing new can be mistaken for leftovers.
    func settleUnlinked() {
        guard !unlinkedSettled else { return }
        unlinkedSettled = true
        for session in sessions where !session.awaitingHostResume && session.indexNeedsSettle {
            session.ensureHistory()
            let settledShell = session.settleOrphanedShellRows()
            let settledWork = session.settleInterruptedWork()
            session.indexNeedsSettle = false
            if settledShell || settledWork {
                dirty.insert(session.id)
            }
        }
    }
    private var unlinkedSettled = false

    /// Reattaches chats to the replies running (or finished) in the background hosts. A chat
    /// whose process a host couldn't confirm (it didn't answer in time) isn't taken as lost:
    /// it keeps waiting, and is reattached when a host answers.
    func resume() async {
        settleUnlinked()
        let survey = await HostClient.shared.survey()
        reattach(survey)
        hostsResumed = true
        if !idleSweepStarted {
            idleSweepStarted = true
            scheduleIdleSweep()
        }
    }

    private func reattach(_ survey: HostSurvey) {
        let found = Set(survey.processes.map(\.id))
        var waiting = 0
        for session in sessions where session.awaitingHostResume {
            let links = [session.record.claudeHost?.processID, session.record.codexHost?.processID, session.record.geminiHost?.processID].compactMap { $0 }
            guard survey.complete || links.allSatisfy(found.contains) else { waiting += 1; continue }
            session.resumeFromHost(survey.processes)
            changed(session, streamed: false)
        }
        // Codex's shared app-server after every chat on it has registered (resumeFromHost).
        if !codexResumed {
            let codexFound = CodexAppServer.all.allSatisfy { $0.savedProcessID.map(found.contains) ?? true }
            if survey.complete || codexFound {
                codexResumed = true
                for codex in CodexAppServer.all { codex.resume(survey.processes) }
            } else { waiting += 1 }
        }
        splitSharedGeminiSessions()
        if !dirty.isEmpty { try? flush() }
        guard waiting > 0 else {
            if resumeRetry > 0 { RuntimeHooks.note("Background host answered; every chat is reattached") }
            resumeRetry = 0
            return
        }
        // Again shortly, then less often; never giving up on a reply that may still be running.
        let delay = [5.0, 10, 20, 30][min(resumeRetry, 3)]
        resumeRetry += 1
        RuntimeHooks.note("Background host didn't confirm \(waiting) chat(s)' replies; they stay reconnecting, trying again in \(Int(delay))s")
        guard !resumeRetryScheduled else { return }
        resumeRetryScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.resumeRetryScheduled = false
                self.reattach(await HostClient.shared.survey())
            }
        }
    }

    /// Earlier forks kept the original chat's Gemini session ID, so both threads wrote into
    /// the same agy session. Detach every idle chat sharing a session ID so each starts its
    /// own clean Gemini session caught up on only its own transcript.
    func splitSharedGeminiSessions() {
        var bySession: [String: [ChatSession]] = [:]
        for session in sessions {
            guard let sid = session.record.gemini?.sessionId, !sid.isEmpty else { continue }
            bySession[sid, default: []].append(session)
        }
        for (sid, group) in bySession where group.count > 1 {
            guard group.allSatisfy({ !$0.awaitingHostResume }) else { continue }
            var split: [String] = []
            for session in group where !session.isRunning {
                session.releaseGeminiProcess()
                session.record.gemini?.sessionId = nil
                session.record.gemini?.inlineMediaBytes = nil
                session.record.gemini?.mediaBudgetExceeded = nil
                session.record.geminiSeenThrough = nil
                changed(session, streamed: false)
                split.append(session.title)
            }
            if !split.isEmpty {
                RuntimeHooks.note("Split shared Gemini session \(sid) across \(split.joined(separator: ", ")); each will start its own session on the next message")
            }
        }
    }

    /// Waits up to `seconds` for a chat to finish reattaching to its reply (just after the
    /// service starts), so a command for it isn't applied to a half-restored chat.
    func waitForHostResume(_ s: ChatSession, seconds: TimeInterval = 20) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while s.awaitingHostResume {
            guard Date() < deadline else { throw RuntimeFailure("This thread is reconnecting to its reply. Try again shortly.") }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    private func scheduleIdleSweep() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
            guard let self else { return }
            self.releaseIdleAgents()
            self.reportIdleWork()
            self.scheduleIdleSweep()
        }
    }

    /// Work threads whose turn ended with background work running, then went quiet without
    /// their agent picking back up, report what they have (ChatSession.reportIdleWork).
    func reportIdleWork(now: Date = Date()) {
        for session in sessions where session.isWorkPending {
            session.reportIdleWork(front: session.record.workOf.flatMap { self.session($0) }, now: now)
        }
    }

    /// All checks and retirement happen on the runtime's main actor, alongside message dispatch.
    func releaseIdleAgents(now: Date = Date()) {
        for session in sessions {
            let claude = session.claudeProcess?.isRunning == true, gemini = session.geminiProcess?.isRunning == true
            guard session.canReleaseIdleAgent, claude || gemini else {
                agentIdleSince[session.id] = nil
                continue
            }
            let since = agentIdleSince[session.id] ?? now
            agentIdleSince[session.id] = since
            // A work thread that has reported (or a returned sidequest) goes at once (ChatSession+Pressure).
            let early = session.releasesAgentWhenDone
            guard early || now.timeIntervalSince(since) >= agentIdleTimeout else { continue }
            if claude {
                session.restartClaudeForNewTools()
                session.record.claudeHost = nil
            }
            if gemini {
                // Its agy session stays: the next message starts a process that resumes it.
                session.releaseGeminiProcess()
            }
            agentIdleSince[session.id] = nil
            dirty.insert(session.id)
            let agent = claude ? "Claude" : "Gemini"
            RuntimeHooks.note(early ? "Released \u{201C}\(session.title)\u{201D}'s \(agent) process: its work is reported" : "Released idle \(agent) tool process")
        }
        for codex in CodexAppServer.all { releaseIdleCodex(codex, now: now) }
        if !dirty.isEmpty { flushNow() }
        evictIdleHistories(now: now)
    }

    /// Unloads full transcripts of idle, already-saved sessions beyond `historyHotLimit` so
    /// multi-day daemon RSS stays bounded without slowing down active chats.
    func evictIdleHistories(now: Date = Date()) {
        let fm = FileManager.default
        let loaded = sessions.filter { $0.historyLoaded }
        guard loaded.count > historyHotLimit else { return }
        let sorted = loaded.sorted {
            max($0.lastHistoryAccessAt, $0.record.updatedAt) > max($1.lastHistoryAccessAt, $1.record.updatedAt)
        }
        for session in sorted.dropFirst(historyHotLimit) {
            guard !dirty.contains(session.id) else { continue }
            let lastTouch = max(session.lastHistoryAccessAt, session.record.updatedAt)
            guard now.timeIntervalSince(lastTouch) >= historyEvictIdleInterval else { continue }
            let id = session.id
            guard fm.fileExists(atPath: file(id).path) else { continue }
            session.unloadHistory { [weak self] in self?.loadHistoryFromDisk(id) }
        }
    }

    /// One machine's app-server: unsubscribes idle threads, then stops it once every chat
    /// using it is idle.
    private func releaseIdleCodex(_ codex: CodexAppServer, now: Date) {
        let codexChats = sessions.filter { ($0.record.codex?.threadId != nil || $0.record.backend == .codex) && $0.codexServer === codex }
        let threads = Dictionary(grouping: codexChats.compactMap { chat in
            chat.record.codex?.threadId.map { ($0, chat) }
        }, by: { $0.0 })
        for (thread, owners) in threads {
            guard codex.isRunning, codex.canUnsubscribeThread(thread), owners.allSatisfy({ $0.1.canReleaseIdleAgent }) else {
                codexThreadIdleSince[thread] = nil
                continue
            }
            let since = codexThreadIdleSince[thread] ?? now
            codexThreadIdleSince[thread] = since
            let early = owners.allSatisfy { $0.1.releasesAgentWhenDone }
            guard early || now.timeIntervalSince(since) >= agentIdleTimeout, !codexThreadCleanup.contains(thread) else { continue }
            codexThreadCleanup.insert(thread)
            Task { @MainActor [weak self] in
                guard let self else { return }
                defer { self.codexThreadCleanup.remove(thread) }
                // Recheck after scheduling: a message may have arrived before this task runs.
                guard self.sessions.filter({ $0.record.codex?.threadId == thread }).allSatisfy({ $0.canReleaseIdleAgent }) else { return }
                await codex.unsubscribeIdleThread(thread)
            }
        }
        if codex.isRunning, codex.canReleaseIdleProcess, codexChats.allSatisfy({ $0.canReleaseIdleAgent }) {
            let since = codexIdleSince[codex.machine ?? ""] ?? now
            codexIdleSince[codex.machine ?? ""] = since
            if now.timeIntervalSince(since) >= agentIdleTimeout || (!codexChats.isEmpty && codexChats.allSatisfy { $0.releasesAgentWhenDone }) {
                codex.terminate()
                for session in codexChats where session.record.codexHost != nil {
                    session.record.codexHost = nil
                    dirty.insert(session.id)
                }
                codexIdleSince[codex.machine ?? ""] = nil
                RuntimeHooks.note("Released idle Codex tool process")
            }
        } else {
            codexIdleSince[codex.machine ?? ""] = nil
        }
    }
    func session(_ id: UUID) -> ChatSession? { sessions.first { $0.id == id } }
    @discardableResult func insert(_ record: ConversationRecord) throws -> ChatSession {
        guard session(record.id) == nil else { throw RuntimeFailure("Conversation already exists") }
        var record = record
        // The Mac may have only a sidebar summary or a few visible rows. Capture context
        // here, from the authoritative parent, before saving/publishing the new child.
        if record.sidechatOf != nil, record.items.isEmpty, record.automationID == nil, record.workOf == nil, record.forkedFrom == nil,
           let source = record.parentContext?.sourceID ?? record.sidequestOf ?? record.sidechatOf,
           let parent = session(source) {
            parent.ensureHistory()
            record.prepareParentContext(from: parent)
        }
        let s=ChatSession(record:record);sessions.insert(s,at:0);attach(s)
        dirty.insert(s.id);publish(s,kind:"chat.created");try flush();return s
    }
    func remove(_ id: UUID) throws {
        guard let s=session(id) else { throw RuntimeFailure("Conversation not found") }
        s.shutdown();sessions.removeAll { $0.id == id };dirty.remove(id)
        navigationSnapshots[id] = nil;navigationJSON[id] = nil
        // Retain attachments: deletion can otherwise destroy files used by forks or a retry.
        // After any save still queued for it, so the file doesn't come back.
        let url=file(id)
        try saveQueue.sync { try FileManager.default.removeItem(at: url) }
        indexStore.remove(id)
        publish(s,kind:"chat.deleted");try persistState()
    }
    func updateDraft(_ s: ChatSession, text: String, attachments: [Attachment]) {
        s.draft=text;s.draftAttachments=attachments
        state.draftByChat[s.id.uuidString]=RuntimeDraft(text:text,attachments:attachments)
        publish(s,kind:"draft.changed");schedulePersist()
    }
    var seenByChat: [String: Date] { state.seenByChat ?? [:] }
    /// Records that a chat was viewed on Mac or phone and notifies connected Mac windows
    /// without loading or rewriting the chat's conversation file.
    func markSeen(_ id: UUID, at date: Date = Date()) {
        guard session(id) != nil else { return }
        var map = state.seenByChat ?? [:]
        let key = id.uuidString
        let effective = max(map[key] ?? .distantPast, date)
        map[key] = effective
        let cutoff = date.addingTimeInterval(-30 * 86400)
        if map.count > 200 { map = map.filter { $0.value > cutoff } }
        state.seenByChat = map
        stateDirty = true
        publishUIRequest("chat.seen", payload: ["chatID": .string(key), "at": .number(effective.timeIntervalSince1970)])
        schedulePersist()
    }
    /// One state save for a burst of changes (typing), half a second after the last.
    private var persistScheduled=false
    private func schedulePersist() {
        guard !persistScheduled else{return}
        persistScheduled=true
        DispatchQueue.main.asyncAfter(deadline:.now()+0.5) { [weak self] in
            guard let self else{return};self.persistScheduled=false
            // Drafts and events, nothing a reply waits on: written in the background.
            self.persistStateInBackground()
        }
    }
    /// Receipts let a retried request be recognised. Old completed ones are never retried,
    /// and keeping every one made each save rewrite megabytes.
    private func pruneReceipts() {
        guard state.commands.count > 2000 else{return}
        let keep=Set(state.commands.sorted{$0.value.date > $1.value.date}.prefix(1000).map(\.key))
        state.commands=state.commands.filter{keep.contains($0.key) || $0.value.state != "completed"}
    }
    func snapshots(workingOnly: Bool = false, summaryOnly: Bool = false) -> [RuntimeChatState] {
        sessions.filter { !workingOnly || $0.isRunning }.map { s in
            if summaryOnly { return navigationSnapshot(s) }
            s.ensureHistory()
            var record=s.record;record.items=Array(record.items.suffix(40))
            return RuntimeChatState(record:record,running:s.isRunning,revision:state.revisions[s.id.uuidString] ?? 0,draft:RuntimeDraft(text:s.draft,attachments:s.draftAttachments),totalCount:s.items.count,pendingItems:s.items.filter{$0.approvalState == .pending},queuedItems:s.queuedItems)
        }
    }

    /// The session list's summaries (`list` with summaryOnly), as sent.
    func navigationList(workingOnly: Bool = false) throws -> JSON {
        .array(try sessions.filter { !workingOnly || $0.isRunning }.map { s in
            let snapshot = navigationSnapshot(s)
            if let cached = navigationJSON[s.id], cached.revision == snapshot.revision { return cached.json }
            let json = try JSON.value(snapshot)
            navigationJSON[s.id] = (snapshot.revision, json)
            return json
        })
    }

    func navigationSnapshot(_ s: ChatSession) -> RuntimeChatState {
        let revision = state.revisions[s.id.uuidString] ?? 0
        if let cached = navigationSnapshots[s.id], cached.revision == revision { return cached }
        if !s.historyLoaded, let summary = s.listSummary {
            let snapshot = RuntimeChatState(
                record: s.record.navigationMetadata(),
                running: s.isRunning,
                revision: revision,
                totalCount: s.transcriptTotalCount ?? 0,
                pendingItems: s.pendingRequests,
                queuedItems: s.projectedQueuedItems,
                summary: summary,
                summaryOnly: true
            )
            navigationSnapshots[s.id] = snapshot
            return snapshot
        }
        // Work on bounded prose before stripping markdown; a single reply can be megabytes.
        func preview(_ item: DisplayItem?) -> String? {
            item.flatMap { ChatSession.firstSentence(of: String($0.text.prefix(4000)), limit: 320) }
        }
        let reply = s.items.last { $0.kind == .assistant && $0.phase == .final && !$0.text.isEmpty }
        let latest = s.items.last { $0.kind == .assistant || $0.kind == .user }
        let image = s.latestThumbnailURL()
        let imageRow = image.flatMap { url in s.items.suffix(300).last { item in
            item.attachments?.contains { $0.url == url } == true || item.text.contains(url.path) || item.text.contains(url.lastPathComponent)
        } }
        let pending = s.pendingRequests
        let action: String?
        if let waiting = pending.last { action = waiting.kind == .questions ? "Has a question for you" : "Waiting for your approval" }
        else if s.isRunning {
            switch s.items.last?.kind {
            case .tool?: action = s.items.last.map { String($0.text.prefix(320)) }
            case .thought?: action = "Thinking…"
            case .assistant?: action = "Writing a reply…"
            default: action = "Working…"
            }
        } else { action = preview(reply) }
        let summary = SessionListSummary(preview: preview(latest), reply: preview(reply), action: action,
            lastNotice: s.items.last.flatMap { $0.kind == .notice ? String($0.text.prefix(320)) : nil },
            messageCount: messageCount(s.items),
            thumbnailPath: image?.path, imageDate: imageRow?.timestamp)
        let snapshot = RuntimeChatState(record: s.record.navigationMetadata(), running: s.isRunning,
            revision: revision, totalCount: s.items.count, pendingItems: pending, queuedItems: s.queuedItems, summary: summary, summaryOnly: true)
        navigationSnapshots[s.id] = snapshot
        return snapshot
    }
    /// Counted in place: copying a long transcript's rows to count them was most of the work.
    private func messageCount(_ items: [DisplayItem]) -> Int {
        var count = 0
        for index in items.indices where items[index].kind == .user || items[index].kind == .assistant { count += 1 }
        return count
    }
    func events(after cursor: Int) -> (resync: Bool, events: [RuntimeEvent]) {
        let oldest=state.events.first?.sequence ?? state.sequence
        return (cursor < oldest-1 || cursor > state.sequence, state.events.filter { $0.sequence > cursor })
    }
    /// Saves changed sessions now, and throws if one can't be written (a command can then
    /// roll back). Waits for any background save first, so writes stay in order.
    func flush(persistState shouldPersistState: Bool = true) throws {
        let (snapshots, refused) = takeDirty()
        var failure: Error?
        var entries: [ConversationIndex.Entry] = []
        saveQueue.sync { [saveEncoder] in
            for (record, url, folder) in snapshots where failure == nil {
                do {
                    try saveEncoder.encode(record).write(to: url, options: .atomic)
                    if let stamp = ConversationIndex.stamp(of: url) {
                        entries.append(ConversationIndex.Entry.make(from: record, stamp: stamp, workingFolder: folder))
                    }
                } catch { failure = error }
            }
        }
        if let failure {
            for (record, _, _) in snapshots { dirty.insert(record.id) }
            if !entries.isEmpty { indexStore.upsert(entries, sync: true) }
            throw failure
        }
        if !entries.isEmpty { indexStore.upsert(entries, sync: true) }
        for (record, _, _) in snapshots { ackHost(record) }
        finishFlush()
        if shouldPersistState { try persistState() }
        if !refused.isEmpty {
            throw RuntimeFailure("Refused to save unloaded chat(s): history could not be loaded")
        }
    }

    /// The same in the background, for the automatic saves while replies stream: encoding a
    /// long session's whole transcript took most of the main thread, and requests waiting
    /// behind it timed out. The main thread only takes a copy; a serial queue writes it.
    private func flushInBackground() {
        let start=DispatchTime.now().uptimeNanoseconds
        let (snapshots, _) = takeDirty()
        let took=DispatchTime.now().uptimeNanoseconds
        saveQueue.async { [weak self, saveEncoder, indexStore] in
            var entries: [ConversationIndex.Entry] = []
            for (record, url, folder) in snapshots {
                do {
                    try saveEncoder.encode(record).write(to: url, options: .atomic)
                    if let stamp = ConversationIndex.stamp(of: url) {
                        entries.append(ConversationIndex.Entry.make(from: record, stamp: stamp, workingFolder: folder))
                    }
                    DispatchQueue.main.async { self?.ackHost(record) }
                } catch {
                    DispatchQueue.main.async {
                        self?.dirty.insert(record.id)
                        RuntimeHooks.note("Runtime save failed: \(error.localizedDescription)")
                    }
                }
            }
            if !entries.isEmpty { indexStore.upsert(entries, sync: false) }
        }
        finishFlush()
        if stateDirty {
            stateDirty = false
            persistStateInBackground()
        }
        onFlushTimed?(Double(took-start)/1e9,Double(DispatchTime.now().uptimeNanoseconds-start)/1e9)
    }

    /// Copies of the changed sessions, ready to write.
    /// Hard guard: a session whose full history has not been loaded from disk is never written
    /// back to `Conversations/` — we load its history first, or refuse and keep it dirty.
    private func takeDirty() -> (snapshots: [(ConversationRecord, URL, String?)], refused: Set<UUID>) {
        var snapshots: [(ConversationRecord, URL, String?)] = []
        var refused: Set<UUID> = []
        for id in dirty {
            guard let session = session(id) else { continue }
            if !session.historyLoaded {
                guard session.ensureHistory() else {
                    RuntimeHooks.note("Refused to save unloaded chat \u{201C}\(session.title)\u{201D} (\(id.uuidString)): history could not be loaded")
                    refused.insert(id)
                    continue
                }
            }
            session.prepareForSave()
            snapshots.append((session.record, file(id), session.workingFolder))
        }
        dirty = refused
        return (snapshots, refused)
    }

    /// The agent host can drop output once it's saved.
    private func ackHost(_ record: ConversationRecord) {
        guard HostClient.shared.isConnected else { return }
        if let link=record.claudeHost { HostClient.shared.ack(id:link.processID,offset:link.offset) }
        if let link=record.geminiHost { HostClient.shared.ack(id:link.processID,offset:link.offset) }
    }

    private func finishFlush() {
        for codex in CodexAppServer.all where codex.isRunning { codex.saveResumeState() }
    }
    /// Main threads news from the other Mac went to since this service started (DaemonContext.newsBusy).
    var newsChats = Set<UUID>()

    func execute(id: String, operation: String, fingerprint: String, body: () throws -> JSON) throws -> JSON {
        guard !id.isEmpty, id.count <= 128 else { throw RuntimeFailure("A bounded request ID is required") }
        if let prior=state.commands[id] {
            guard prior.operation==operation,prior.fingerprint==fingerprint else { throw RuntimeFailure("Request ID reused for a different command") }
            if let result=prior.result { return result }
            throw RuntimeFailure("Command delivery is uncertain after interruption; inspect the session before explicitly retrying with a new request ID")
        }
        guard state.commands.count<100_000 else{throw RuntimeFailure("Command receipt storage is full; no action was applied")}
        state.commands[id]=CommandReceipt(operation:operation,fingerprint:fingerprint,state:"dispatching")
        try persistState()
        do {
            let result=try body();try flush(persistState: false)
            state.commands[id]?.result=result;state.commands[id]?.state="completed"
            pruneReceipts();try persistState();return result
        } catch {
            state.commands[id]?.state="delivery_uncertain";try? persistState();throw error
        }
    }
    func executeAsync(id: String, operation: String, fingerprint: String, body: () async throws -> JSON) async throws -> JSON {
        guard !id.isEmpty, id.count <= 128 else { throw RuntimeFailure("A bounded request ID is required") }
        if let prior=state.commands[id] {
            guard prior.operation==operation,prior.fingerprint==fingerprint else { throw RuntimeFailure("Request ID reused for a different command") }
            if let result=prior.result { return result }
            throw RuntimeFailure("Command delivery is uncertain after interruption; inspect the session before explicitly retrying with a new request ID")
        }
        guard state.commands.count<100_000 else{throw RuntimeFailure("Command receipt storage is full; no action was applied")}
        state.commands[id]=CommandReceipt(operation:operation,fingerprint:fingerprint,state:"dispatching")
        try persistState()
        do {
            let result=try await body();try flush(persistState: false)
            state.commands[id]?.result=result;state.commands[id]?.state="completed"
            pruneReceipts();try persistState();return result
        } catch {
            state.commands[id]?.state="delivery_uncertain";try? persistState();throw error
        }
    }
    func updateStudios(_ studios:[Studio]) throws {
        try encoder.encode(studios).write(to:root.appendingPathComponent("Studios.json"),options:.atomic)
        self.studios=studios
        publishConfiguration()
    }
    func updateHubs(_ hubs: [Hub]) throws {
        try Hubs.save(hubs, to: root)
        hubsOnDisk = try? Data(contentsOf: root.appendingPathComponent("Hubs.json"))
        self.hubs = hubs
        publishConfiguration()
    }
    /// Takes in Hubs.json when something else rewrote it: the workspace sync does when a Space is
    /// made on another Mac. Without this the Space stayed hidden until the service restarted, and
    /// the next Hub change here saved over it. A missing or unreadable file changes nothing.
    @discardableResult
    func refreshHubs() -> Bool {
        guard let data = try? Data(contentsOf: root.appendingPathComponent("Hubs.json")), data != hubsOnDisk,
              let fresh = Hubs.decode(data) else { return false }
        hubsOnDisk = data
        hubs = fresh
        publishConfiguration()
        return true
    }
    func updateChatCategories(_ config: ChatCategoryConfig) throws {
        try ChatCategories.save(config, to: root)
        self.chatCategories = config
        publishConfiguration()
    }
    func publishConfiguration() {
        state.sequence += 1
        let event=RuntimeEvent(sequence:state.sequence,revision:0,kind:"runtime.configuration")
        state.events.append(event)
        if state.events.count>4096{state.events.removeFirst(state.events.count-4096)}
        onEvent?(event)
    }
    private func file(_ id: UUID) -> URL { root.appendingPathComponent("Conversations/\(id.uuidString).json") }
    func publishUIRequest(_ kind:String,payload:JSON) {
        state.sequence += 1
        onEvent?(RuntimeEvent(sequence:state.sequence,revision:0,kind:kind,payload:payload))
    }
    /// Session files are written here, one at a time (see flush).
    private let saveQueue=DispatchQueue(label:"chatterbox.runtime.save",qos:.utility)
    /// The save queue's own encoder (JSONEncoder isn't safe to share across threads).
    private let saveEncoder: JSONEncoder = { let e=JSONEncoder();e.dateEncodingStrategy = .iso8601;return e }()
    /// Waits for every queued session save (tests, and before the service exits).
    func waitForSaves() { saveQueue.sync {}; indexStore.wait(); stateQueue.sync {} }
    /// runtime-state.json: command receipts, events, drafts (about 1 MB). Written on its own
    /// serial queue, so every write lands in the order it was asked for. A receipt that must be
    /// on disk before its reply waits for its write (persistState); the saves while replies
    /// stream don't (persistStateInBackground): encoding it took 8% of the main thread then.
    private let stateQueue=DispatchQueue(label:"chatterbox.runtime.state",qos:.utility)
    private let stateEncoder: JSONEncoder = { let e=JSONEncoder();e.dateEncodingStrategy = .iso8601;return e }()
    private var stateFile: URL { root.appendingPathComponent("runtime-state.json") }
    private func persistState() throws {
        stateDirty = false
        let snapshot=state,file=stateFile
        try stateQueue.sync { [stateEncoder] in try stateEncoder.encode(snapshot).write(to:file,options:.atomic) }
    }
    private func persistStateInBackground() {
        stateDirty = false
        let snapshot=state,file=stateFile
        stateQueue.async { [stateEncoder] in
            do { try stateEncoder.encode(snapshot).write(to:file,options:.atomic) }
            catch { DispatchQueue.main.async { RuntimeHooks.note("Runtime save failed: \(error.localizedDescription)") } }
        }
    }
    private func loadHistoryFromDisk(_ id: UUID) -> ConversationRecord? {
        let url = file(id)
        do {
            let record = try decoder.decode(ConversationRecord.self, from: Data(contentsOf: url))
            historyLoadCount += 1
            return record
        } catch {
            RuntimeHooks.note("Failed to load history for \(id.uuidString): \(error.localizedDescription)")
            return nil
        }
    }

    private func attach(_ session: ChatSession) {
        session.onChange = { [weak self] s in self?.changed(s,streamed:false) }
        session.onStreamed = { [weak self] s in self?.changed(s,streamed:true) }
        if !session.historyLoaded {
            let id = session.id
            session.historyLoader = { [weak self] in self?.loadHistoryFromDisk(id) }
        }
    }
    private func changed(_ s: ChatSession, streamed: Bool) {
        if !streamed, s.record.mainPending == true, s.items.contains(where: { $0.kind == .user }) { RuntimeHooks.firstMessage(s) }
        s.lastHistoryAccessAt = Date()
        agentIdleSince[s.id] = nil
        if let thread = s.record.codex?.threadId { codexThreadIdleSince[thread] = nil }
        if s.record.codex?.threadId != nil || s.record.backend == .codex { codexIdleSince[s.record.runOn ?? ""] = nil }
        dirty.insert(s.id)
        let before=wasRunning[s.id] ?? false
        if before != s.isRunning {
            let silent = !s.isRunning && s.skipFinishedAlert
            if silent { s.skipFinishedAlert = false }
            publish(s,kind:s.isRunning ? "turn.started":"turn.finished",payload:silent ? ["silent":.bool(true)] : nil)
        }
        wasRunning[s.id]=s.isRunning
        // This runs for every streamed chunk, so it mustn't read a long chat's whole transcript
        // each time (that kept the service busy enough to stall every request). New cards
        // arrive at the end, so a streamed change checks only the recent rows.
        if s.historyLoaded {
            var pending=pendingByChat[s.id] ?? []
            let recent=streamed ? s.items.suffix(64) : s.items[...]
            for card in recent where card.approvalState == .pending && !pending.contains(card.id) {
                pending.insert(card.id);publish(s,kind:card.kind == .questions ? "question.waiting":"approval.waiting")
            }
            // Answered cards: only chats with one waiting need a look.
            if !pending.isEmpty {
                var still=Set<UUID>()
                for card in s.items where pending.contains(card.id) {
                    if card.approvalState == .pending { still.insert(card.id) }
                    else { publish(s,kind:card.kind == .questions ? "question.resolved":"approval.resolved") }
                }
                pending=still
            }
            pendingByChat[s.id]=pending
        }
        if !streamed {
            publish(s,kind:"chat.changed")
            guard !nonStreamFlushScheduled else { return }
            nonStreamFlushScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.nonStreamFlushScheduled = false
                if !self.dirty.isEmpty || self.stateDirty { self.flushNow() }
            }
            return
        }
        progressPending.insert(s.id)
        guard !progressTimerArmed else { return }
        progressTimerArmed = true
        DispatchQueue.main.asyncAfter(deadline:.now()+0.1) { [weak self] in
            guard let self else { return }
            self.progressTimerArmed = false
            let pendingIDs = self.progressPending
            self.progressPending.removeAll(keepingCapacity: true)
            for id in pendingIDs {
                if let chat = self.session(id) {
                    self.publish(chat, kind: "turn.progress")
                }
            }
            // Saving writes the chat's whole transcript and the runtime state; ten times a second
            // that kept the service busy on long chats. While streaming, save at most once a
            // second (clients still get progress every 0.1 s); anything else saves right away.
            if Date().timeIntervalSince(self.lastFlush) < 1 { self.flushSoon(); return }
            self.flushNow()
        }
    }
    private var lastFlush=Date.distantPast,flushPending=false
    private func flushNow() {
        lastFlush=Date()
        flushInBackground()
    }
    private func flushSoon() {
        guard !flushPending else { return }
        flushPending=true
        DispatchQueue.main.asyncAfter(deadline:.now()+1) { [weak self] in
            guard let self else { return };self.flushPending=false
            if !self.dirty.isEmpty { self.flushNow() }
        }
    }
    private func publish(_ s: ChatSession, kind: String, payload: JSON? = nil) {
        state.sequence += 1;state.revisions[s.id.uuidString,default:0] += 1
        if kind != "turn.progress" { stateDirty = true }
        let e=RuntimeEvent(sequence:state.sequence,chatID:s.id,revision:state.revisions[s.id.uuidString]!,kind:kind,payload:payload)
        state.events.append(e);if state.events.count>4096 {state.events.removeFirst(state.events.count-4096)}
        onEvent?(e)
    }
}
