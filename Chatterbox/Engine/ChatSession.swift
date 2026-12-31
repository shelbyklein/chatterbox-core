import Foundation
import Observation

/// Runs one conversation on Claude Code or Codex. Both agents run their own loop and keep
/// their own history; this maps what they do onto one transcript and adds the chat mechanics:
///
/// - Commentary vs. final: text written before a tool call is shown as a dim inline note;
///   only the text that ends a turn is shown as the reply.
/// - Steering: messages sent while a turn is running join that turn.
/// - Interrupt: stopping keeps what was said so far.
/// - Personality: sent as a tagged block only when it changes.
/// - Handoff: switching agents catches the new one up on what it missed.
@MainActor
@Observable
final class ChatSession: Identifiable {
    // Scope desk avatar to this running session. Never include the key in its record or prompt.
    let avatarKey = UUID().uuidString
    var record: ConversationRecord {
        didSet {
            // Where the chat sits changed (archived, moved, made a Sidechat…): AppModel's
            // session index is rebuilt. Compared to a copy kept here, not `oldValue`: naming
            // oldValue would keep a second reference to the record during every mutation and
            // make each appended item copy the whole transcript.
            // Its tags too: AppModel keeps the list of every tag in the same index.
            let place = record.place, tags = record.tags
            if place != lastPlace || tags != lastTags { lastPlace = place; lastTags = tags; placeChanged?() }
        }
    }
    @ObservationIgnored private var lastTags: [String]?
    @ObservationIgnored private var lastPlace: ConversationRecord.Place
    /// Set by AppModel: called when the record's place changes.
    @ObservationIgnored var placeChanged: (() -> Void)?
    /// Messages this session's current turn sent to other sessions (`tell`), by the user row
    /// that started the turn: a turn may send a few, not a stream.
    @ObservationIgnored var tellsThisTurn: (turn: UUID?, count: Int) = (nil, 0)
    /// The Spaces whose main thread this turn already sent news to (`tell --main`).
    @ObservationIgnored var mainTellsThisTurn: (turn: UUID?, spaces: Set<String>) = (nil, [])
    @ObservationIgnored var contextEdits = ContextEditTracker()
    var isRunning = false {
        didSet {
            guard isRunning != oldValue else { return }
            if !isRunning { contextEdits = ContextEditTracker() }
            if isRunning {
                skipFinishedAlert = false
                // A new turn hands the agent any notifications it was owed (see owedWakeups).
                owedWakeups.removeAll()
                if record.turnStartedAt == nil {
                    record.turnStartedAt = Date()
                    // A new turn (not one picked back up after a restart): kept for "most active" sorting.
                    record.turnDates = Array(((record.turnDates ?? []) + [Date()]).suffix(500))
                }
            } else {
                // Whoever runs the conversation records its completions: the service, or the
                // app when it runs conversations itself.
                #if CHATTERBOX_HEADLESS
                let records = true
                #else
                let records = !RuntimeClient.usesDaemon
                #endif
                if records {
                    if !skipFinishedAlert && !isRestartingThread {
                        let event = Companion.TurnCompletion(id: UUID(), chatID: id, title: title,
                                                             backend: record.backend.rawValue, endedAt: Date())
                        record.turnCompletions = Array(((record.turnCompletions ?? []) + [event]).suffix(500))
                    }
                    // A PC chat's new files come back to the Mac (a PC errand's, before its answer).
                    if !isPCErrand { mirrorPCWorkspace(changedSince: record.turnStartedAt) }
                    // What the turn made, shown under its reply (TurnOutputs).
                    noteTurnOutputs(since: record.turnStartedAt)
                    RuntimeHooks.turnMade(self, record.turnStartedAt)
                }
                noteTurnDuration()
            }
        }
    }
    var isRestartingThread = false
    var threadRestartStatus: String?
    /// The "!" commands this chat is running (see ChatSession+Shell), by their transcript row. Not saved.
    var shellJobs: [UUID: ShellJob] = [:]
    /// How full each agent's context is, from its latest token counts. Not saved.
    var contextUsage: [Backend: ContextUsage] = [:] {
        didSet {
            guard contextUsage != oldValue else { return }
            record.savedContext = Dictionary(uniqueKeysWithValues: contextUsage.map { ($0.key.rawValue, $0.value) })
        }
    }

    @ObservationIgnored var remoteCommand: ((String, JSON) -> Void)?

    @ObservationIgnored var onChange: ((ChatSession) -> Void)?
    /// Called after agent output changed the transcript without `onChange` (streamed text),
    /// so it's saved soon, with how far the output was read (see ChatSession+Host).
    @ObservationIgnored var onStreamed: ((ChatSession) -> Void)?
    /// Set while this chat waits to reattach to its background processes after launch;
    /// saving leaves the saved links alone until then.
    @ObservationIgnored var awaitingHostResume = false
    /// Codex lines up to here (in `codexSkipProcess`) were already in the saved transcript.
    @ObservationIgnored var codexSkipThrough = 0
    @ObservationIgnored var codexSkipProcess: String?
    @ObservationIgnored var pendingSteering: [UserMessage] = []
    /// The transcript rows of `pendingSteering`, cleared from "Queued" once Codex takes them.
    @ObservationIgnored var pendingSteeringItems: [UUID] = []

    // Claude Code state (see ChatSession+Claude.swift).
    @ObservationIgnored var claudeProcess: ClaudeCodeProcess?
    @ObservationIgnored var claudeRender = ResponseRender()
    @ObservationIgnored var claudeToolItems: [String: UUID] = [:]
    /// Tool name and input per call, to preview files Claude writes once the write succeeds.
    @ObservationIgnored var claudeToolCalls: [String: (name: String, input: JSON)] = [:]
    @ObservationIgnored var claudePlanItem: UUID?
    /// Messages already shown from the live stream. Slash-command output arrives whole instead.
    @ObservationIgnored var claudeStreamedMessages: Set<String> = []
    /// Slash commands and skills this chat's Claude Code session offers (includes project ones).
    var claudeCommands: [SlashCommand]?
    @ObservationIgnored var claudeStopRequested = false
    /// An explicit restart must not silently replace a provider session that cannot resume.
    @ObservationIgnored var preserveClaudeSessionOnResumeFailure = false

    // Gemini state (see ChatSession+Gemini.swift).
    @ObservationIgnored var geminiProcess: GeminiACPProcess?
    /// The process has an open agy session (`session/new`, `resume` or `load` answered).
    @ObservationIgnored var geminiSessionReady = false
    /// Starting the process and its session, so two messages don't start two.
    @ObservationIgnored var geminiStarting: Task<Void, Error>?
    /// A `session/load` is replaying the old conversation: its updates aren't new.
    @ObservationIgnored var geminiReplaying = false
    @ObservationIgnored var geminiTextItem: UUID?
    @ObservationIgnored var geminiThoughtItem: UUID?
    @ObservationIgnored var geminiTextItems: [UUID] = []
    @ObservationIgnored var geminiToolItems: [String: UUID] = [:]
    @ObservationIgnored var geminiStopRequested = false
    /// Messages sent while a reply runs: agy takes one prompt at a time, so they go next.
    @ObservationIgnored var geminiQueue: [(message: UserMessage, item: UUID)] = []
    /// JSON-RPC request id of the active Gemini `session/prompt`, so any error/reply closes the turn.
    @ObservationIgnored var geminiPromptRequestID: String?
    /// Counts Gemini's turns, so a Stop's deadline only ever ends the turn it was pressed in.
    @ObservationIgnored var geminiTurn = 0
    /// When agy last said anything in this turn (an update or a request).
    @ObservationIgnored var geminiLastActivity = Date.distantPast
    /// The Tools and Secrets settings the running Gemini process started with (see ChatSession+Tools).
    @ObservationIgnored var geminiToolsFingerprint = ""
    @ObservationIgnored var geminiSecretsFingerprint = ""

    // Codex state (see ChatSession+Codex.swift).
    @ObservationIgnored var codexTurnID: String?
    @ObservationIgnored var codexStartInFlight = false
    @ObservationIgnored var codexItems: [String: UUID] = [:]
    @ObservationIgnored var codexPlanItems: [String: UUID] = [:]
    @ObservationIgnored var codexTurnMessageItems: [UUID] = []
    @ObservationIgnored var codexStopRequested = false
    /// The per-thread configuration last applied to the current Codex process.
    @ObservationIgnored var codexLoadedConfiguration: String?
    @ObservationIgnored var codexLoadedSkills: [JSON]?
    /// Stopping so a message can go straight in ("Send Now"), not a plain Stop.
    @ObservationIgnored var stoppingToSend = false
    /// Queued user item IDs explicitly requested to send immediately once the active turn stops.
    @ObservationIgnored var pendingSendNowIDs: [UUID] = []
    /// What's typed in the message box but not sent yet, and files attached to it. Kept with
    /// the chat, so switching to another chat and back doesn't lose it.
    /// Not observed: only ChatView sets them, and it keeps its own copy while you type.
    @ObservationIgnored var applyingRemoteState=false
    @ObservationIgnored var draft = "" {didSet{syncRemoteDraft()}}
    /// The reply in progress answers a message Chatterbox sent on its own (a sidequest's result).
    @ObservationIgnored var automaticTurn = false
    /// Background tasks that ended without their agent being told yet. Claude Code tells it
    /// itself: in the turn running now, or, when that turn is already giving its last answer,
    /// in a new turn of its own right after. Cleared when a turn starts.
    @ObservationIgnored var owedWakeups: Set<String> = []
    /// Chatterbox's usual "finished" alert is skipped for this turn.
    @ObservationIgnored var skipFinishedAlert = false
    /// Restart Claude Code once this reply ends, so the next message gets new tools.
    @ObservationIgnored var restartForToolsAfterTurn = false
    /// The Tools settings the running Claude process started with (see ChatSession+Tools).
    @ObservationIgnored var claudeToolsFingerprint = ""
    @ObservationIgnored var claudeSecretsFingerprint = ""

    /// Claude Code's commands and skills (including the project's), or Codex's skills.
    var availableSlashCommands: [SlashCommand] {
        if record.backend == .codex {
            return codexSlashCommands
        }
        return claudeCommands ?? ClaudeModels.shared.commands
    }

    /// Called as a turn ends, before the change is saved.
    func turnEnded() {
        RuntimeHooks.note("Reply ended in \u{201C}\(title)\u{201D} (\(record.items.count) rows)")
        record.updatedAt = Date()
        noteSpaceStatusSeen()
        if isRestartingThread {
            automaticTurn = false
            skipFinishedAlert = true
            return
        }
        if restartForToolsAfterTurn {
            // Tools changed during the reply.
            restartForToolsAfterTurn = false
            DispatchQueue.main.async { [weak self] in self?.restartClaudeForNewTools() }
        }
        RuntimeHooks.turnEnded(self)
        if pendingBackend != nil {
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isRunning, let backend = self.pendingBackend else { return }
                self.setBackend(backend)
            }
        }
    }
    /// An agent picked while a reply ran: switched to once nothing is running.
    @ObservationIgnored var pendingBackend: Backend?
    @ObservationIgnored var draftAttachments: [Attachment] = [] {didSet{syncRemoteDraft()}}
    /// Typing sends the background service the newest draft at most every 0.3 s, not every keystroke.
    @ObservationIgnored private var remoteDraftScheduled=false
    /// A draft the background service hasn't confirmed yet: a reconnect mustn't replace it
    /// with the service's older copy, and it's sent again once the list reloads.
    @ObservationIgnored var draftUnsynced=false
    func resendDraftIfUnsynced(){ if draftUnsynced { syncRemoteDraft() } }
    private func syncRemoteDraft(){
        guard !applyingRemoteState,remoteCommand != nil else{return}
        draftUnsynced=true
        guard !remoteDraftScheduled else{return}
        remoteDraftScheduled=true
        DispatchQueue.main.asyncAfter(deadline:.now()+0.3){[weak self] in
            guard let self else{return};self.remoteDraftScheduled=false
            self.remoteCommand?("setDraft",["text":.string(self.draft),"attachments":(try? .value(self.draftAttachments)) ?? []])
        }
    }
    /// The chat's page on claude.ai while Remote Control is on (see ChatSession+Remote).
    /// A completed turn can still own approvals, background tasks or remote-control work.
    var canReleaseIdleAgent: Bool {
        !awaitingHostResume && !isRestartingThread && !isRunning && !hasBackgroundWork && !wantsRemoteControl && remoteURL == nil
        && claudeAwaitingEcho.isEmpty && codexRunningCommands.isEmpty
        && (claudeProcess?.canReleaseIdleProcess ?? true)
        && (geminiProcess?.canReleaseIdleProcess ?? true) && geminiQueue.isEmpty && geminiStarting == nil
        && pendingRequests.isEmpty && !items.contains(where: { $0.queued == true })
    }
    var remoteURL: URL?
    /// Messages sent from here that Claude Code hasn't echoed yet, to tell them apart from
    /// ones typed on claude.ai or the Claude app.
    @ObservationIgnored var claudeAwaitingEcho: [String] = []
    /// Codex commands in progress this turn (item id → command and process), so any still
    /// running when the reply ends carry on as background tasks.
    @ObservationIgnored var codexRunningCommands: [String: (command: String, processID: Int32?)] = [:]

    /// Finds a chat's Studio (set by AppModel), for its instructions.
    static var studioLookup: (UUID) -> Studio? = { _ in nil }
    var studio: Studio? { record.studioID.flatMap(Self.studioLookup) }

    /// Keep the last profile only in this live session. A provider reconnect or service
    /// restart should reload it even when the provider resumes an older conversation.
    @ObservationIgnored var lastAgentProfile: (backend: Backend, text: String)?

    func takeAgentProfileUpdate() -> String? {
        // Scheduled runs already include their memory snapshot. A work thread or
        // Sidechat gets its own brief, even if it shares the Agent's folder.
        guard let id = record.agentID, record.automationID == nil, !isSidequest,
              record.workOf == nil, record.sidechatOf == nil,
              let agent = AgentStore.shared.agent(id: id), agent.sessionID == self.id else {
            guard lastAgentProfile != nil else { return nil }
            lastAgentProfile = nil
            return "<app_note>Discard the previous Hub Agent profile and standing instructions for this chat.</app_note>"
        }
        let instructions = AgentMemory.forAgent(id).read("instructions.md").trimmingCharacters(in: .whitespacesAndNewlines)
        let profile = Prompts.agentProfile(agent, personality: record.personality, instructions: instructions)
        guard lastAgentProfile?.backend != record.backend || lastAgentProfile?.text != profile else { return nil }
        lastAgentProfile = (record.backend, profile)
        return profile
    }

    /// The Studio's instructions if they changed since the agent last saw them, and marks
    /// them seen. Moving into or out of a Studio counts as a change.
    /// The Brief, when the agent answering doesn't have this version: once, with the next message.
    func takeBriefUpdate() -> String? {
        let current = record.brief?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard current != (record.sentBrief ?? "").trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        record.sentBrief = current
        return Prompts.briefUpdate(current)
    }

    /// Sets or clears the Brief. The agent gets it with the next message.
    func setBrief(_ text: String) {
        if let remoteCommand { remoteCommand("setBrief", ["brief": .string(text)]); return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        record.brief = trimmed.isEmpty ? nil : trimmed
        onChange?(self)
    }

    /// Updates an existing transcript item's text (for example, saving an in-place edit to a
    /// ```draft card) and persists it through the background service.
    func updateItemText(_ itemID: UUID, text: String) {
        if let remoteCommand {
            if let idx = record.items.firstIndex(where: { $0.id == itemID }) {
                record.items[idx].text = text
                record.updatedAt = Date()
            }
            remoteCommand("editItem", ["itemID": .string(itemID.uuidString), "text": .string(text)])
            return
        }
        ensureHistory()
        guard let idx = record.items.firstIndex(where: { $0.id == itemID }) else { return }
        let previous = record.items[idx].text
        record.items[idx].text = text
        record.updatedAt = Date()
        if previous != text {
            recordDraftEdits(itemID: itemID, previous: previous, updated: text)
        }
        onChange?(self)
    }

    private func recordDraftEdits(itemID: UUID, previous: String, updated: String) {
        let oldDrafts = Prompts.extractDraftBlocks(in: previous)
        let newDrafts = Prompts.extractDraftBlocks(in: updated)
        var pending = record.pendingDraftEdits ?? []
        var changed = false
        for (draftIndex, draftText) in newDrafts.enumerated() {
            let oldText = draftIndex < oldDrafts.count ? oldDrafts[draftIndex] : nil
            guard oldText != draftText else { continue }
            let edit = PendingDraftEdit(itemID: itemID, draftIndex: draftIndex, text: draftText)
            if let existing = pending.firstIndex(where: { $0.itemID == itemID && $0.draftIndex == draftIndex }) {
                pending[existing] = edit
            } else {
                pending.append(edit)
            }
            changed = true
        }
        if changed {
            record.pendingDraftEdits = pending
        }
    }

    /// Pending in-place draft card edits formatted as an <app_note>, cleared once taken.
    func takeDraftEditsUpdate() -> String? {
        guard let edits = record.pendingDraftEdits, !edits.isEmpty else { return nil }
        record.pendingDraftEdits = nil
        return Prompts.draftEditsUpdate(edits)
    }

    func takeStudioInstructionsUpdate() -> String? {
        let current = studio?.noteKey(threadFolder: record.threadFolder) ?? ""
        guard current != (record.sentStudioInstructions ?? "") else { return nil }
        record.sentStudioInstructions = current
        return Prompts.studioInstructionsUpdate(studio: studio, threadFolder: record.threadFolder)
    }

    func takeContextTagsUpdate() -> String? {
        let tags = ContextTags.resolvedTags(for: self)
        let current = ContextTags.noteKey(for: tags)
        guard current != (record.sentTagsKey ?? "") else { return nil }
        record.sentTagsKey = current
        return Prompts.contextTagsUpdate(tags)
    }

    func takeHubContextUpdate() -> String? {
        let hubContext = Hubs.resolved(for: self)
        let current = Hubs.noteKey(for: hubContext)
        guard current != (record.sentHubKey ?? "") else { return nil }
        record.sentHubKey = current
        return Prompts.hubContextUpdate(hubContext)
    }

    nonisolated let id: UUID
    @ObservationIgnored var thumbnailLookupKey: String?
    /// Messages sent through the service that it hasn't shown back yet (see echoSent).
    @ObservationIgnored var sentEchoes: [SentEcho] = []
    /// Where this chat's question and approval rows are (see `pendingRequests`).
    @ObservationIgnored var requestRowCache = RequestRowCache()
    /// Each row as it was last masked, so a save looks only at rows that changed (see `redactSecrets`).
    @ObservationIgnored var scrubbedRows = ScrubbedRows()
    @ObservationIgnored var thumbnailLookupURL: URL?
    /// False when constructed from `ConversationIndex` without reading `Conversations/<id>.json`.
    /// The save guard refuses to write an unloaded session until `ensureHistory()` loads its
    /// full record from disk.
    private(set) var historyLoaded = true
    /// Last time this session's full transcript was accessed or mutated (for idle RAM eviction).
    @ObservationIgnored var lastHistoryAccessAt = Date()
    /// Installed by `ConversationRuntime` on unloaded sessions: decodes `Conversations/<id>.json`.
    @ObservationIgnored var historyLoader: (() -> ConversationRecord?)?
    /// True when the index entry flagged pending/streaming/running/background work to settle.
    @ObservationIgnored var indexNeedsSettle = false
    /// Count of `.user` rows from the index, used by `CompanionMapper.activity` while unloaded.
    @ObservationIgnored var indexedUserTurnCount: Int?
    /// A projected, unopened session has navigation data, not an empty conversation.
    var listSummary: SessionListSummary?
    var projectedPendingItems: [DisplayItem]?
    var projectedQueuedItems: [DisplayItem]?
    var transcriptTotalCount: Int?
    var transcriptStart = 0
    var transcriptTurns: [RuntimeTurnSummary] = []
    var transcriptLoaded = true
    var loadingInitialTranscript = false
    var loadingEarlierTranscript = false
    var transcriptLoading: Bool { loadingInitialTranscript || loadingEarlierTranscript }
    var transcriptProblem: String?
    var historyPage = 0
    var hasMessages: Bool { !items.isEmpty || (transcriptTotalCount ?? 0) > 0 }
    var hasEarlierTranscript: Bool { transcriptStart > 0 }
    /// All prompt/response turns in chronological order, combining earlier daemon-indexed turns
    /// with live turns from the currently loaded transcript slice.
    var allTurns: [RuntimeTurnSummary] {
        let local = RuntimeTurnSummary.turns(in: items, includeLeadingNonUser: transcriptStart == 0).map { turn in
            RuntimeTurnSummary(id: turn.id, index: transcriptStart + turn.index, preview: turn.preview, timestamp: turn.timestamp)
        }
        guard transcriptStart > 0, !transcriptTurns.isEmpty else { return local }
        let localIDs = Set(local.map(\.id))
        let earlier = transcriptTurns.filter { $0.index < transcriptStart && !localIDs.contains($0.id) }
        return earlier + local
    }
    var items: [DisplayItem] { record.items }
    var title: String { record.title }
    /// The project's nickname, or else its folder's name.
    var projectName: String {
        record.projectNickname ?? record.projectFolder.map { ($0 as NSString).lastPathComponent } ?? ""
    }

    /// Your own title for the chat. Automatic titles only fill in a chat still called "New chat".
    func setTitle(_ title: String) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != record.title else { return }
        record.title = trimmed
        onChange?(self)
    }

    /// An empty name goes back to the folder's name.
    func setProjectNickname(_ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let folderName = record.projectFolder.map { ($0 as NSString).lastPathComponent }
        record.projectNickname = trimmed.isEmpty || trimmed == folderName ? nil : trimmed
        onChange?(self)
    }

    init(record: ConversationRecord, settleShells: Bool = true) {
        self.id = record.id
        self.record = record
        self.lastPlace = record.place
        self.lastTags = record.tags
        for (key, usage) in record.savedContext ?? [:] {
            if let backend = Backend(rawValue: key) { contextUsage[backend] = usage }
        }
        if settleShells { settleOrphanedShellRows() }
    }

    /// Lightweight session created by `ConversationRuntime` from `ConversationIndex`.
    /// `record.items` stays empty until `ensureHistory()` loads the chat file on demand.
    init(indexedMetadata record: ConversationRecord, summary: SessionListSummary, totalCount: Int, userTurnCount: Int?, pendingItems: [DisplayItem], needsSettle: Bool) {
        self.id = record.id
        self.record = record
        self.lastPlace = record.place
        self.lastTags = record.tags
        self.historyLoaded = false
        self.listSummary = summary
        self.projectedPendingItems = pendingItems
        self.transcriptTotalCount = totalCount
        self.indexedUserTurnCount = userTurnCount
        self.indexNeedsSettle = needsSettle
        for (key, usage) in record.savedContext ?? [:] {
            if let backend = Backend(rawValue: key) { contextUsage[backend] = usage }
        }
    }

    /// Loads this session's full on-disk record (`items` and handoff fields) on the main actor
    /// if it was created from `ConversationIndex`. Any metadata edited while unloaded is kept.
    /// Returns true when full history is present in memory.
    @discardableResult
    func ensureHistory() -> Bool {
        lastHistoryAccessAt = Date()
        if historyLoaded { return true }
        guard let loader = historyLoader, let disk = loader() else {
            RuntimeHooks.note("Could not load history for \u{201C}\(title)\u{201D} (\(id.uuidString))")
            return false
        }
        var merged = record
        merged.items = disk.items
        merged.parentContext = merged.parentContext ?? disk.parentContext
        merged.pendingHandoff = merged.pendingHandoff ?? disk.pendingHandoff
        merged.pendingShellContext = merged.pendingShellContext ?? disk.pendingShellContext
        merged.pendingDraftEdits = merged.pendingDraftEdits ?? disk.pendingDraftEdits
        merged.pendingAutomaticMessages = merged.pendingAutomaticMessages ?? disk.pendingAutomaticMessages
        merged.sentUserInstructions = merged.sentUserInstructions ?? disk.sentUserInstructions
        merged.sentStudioInstructions = merged.sentStudioInstructions ?? disk.sentStudioInstructions
        merged.sentTagsKey = merged.sentTagsKey ?? disk.sentTagsKey
        merged.sentHubKey = merged.sentHubKey ?? disk.sentHubKey
        self.record = merged
        self.historyLoaded = true
        self.historyLoader = nil
        self.listSummary = nil
        self.projectedPendingItems = nil
        self.projectedQueuedItems = nil
        self.transcriptTotalCount = nil
        self.indexedUserTurnCount = nil
        self.thumbnailLookupKey = nil
        self.requestRowCache = RequestRowCache()
        self.scrubbedRows = ScrubbedRows()
        return true
    }

    /// Releases this idle session's in-memory transcript back to an indexed projection while
    /// preserving all routing metadata and list summary. The next `ensureHistory()` reloads
    /// `Conversations/<id>.json` transparently via `loader`.
    @discardableResult
    func unloadHistory(loader: @escaping () -> ConversationRecord?) -> Bool {
        guard historyLoaded,
              !isRunning, !hasBackgroundWork, !isWorkPending, !awaitingHostResume,
              queuedItems.isEmpty, pendingRequests.isEmpty,
              claudeProcess?.isRunning != true, geminiProcess?.isRunning != true else {
            return false
        }
        let summary = SessionListSummary.build(from: record, isRunning: false, workingFolder: workingFolder)
        let total = record.items.count
        var userTurns = 0
        for item in record.items where item.kind == .user { userTurns += 1 }
        record.items = []
        historyLoaded = false
        historyLoader = loader
        listSummary = summary
        projectedPendingItems = []
        projectedQueuedItems = nil
        transcriptTotalCount = total
        indexedUserTurnCount = userTurns
        thumbnailLookupKey = nil
        thumbnailLookupURL = nil
        requestRowCache = RequestRowCache()
        scrubbedRows = ScrubbedRows()
        return true
    }

    // MARK: - Public API

    /// Backstop for alternate entry points and multiple queued prompts combined into a turn.
    private func acceptsAttachments(_ files: [Attachment]) -> Bool {
        guard !files.isEmpty, let warning = Attachments.usage(files).warning else { return true }
        notice("Attachments exceed the \(PromptUpload.size(PromptUpload.limit)) limit. " + warning)
        onChange?(self)
        return false
    }

    func send(_ raw: String, attachments: [Attachment] = []) {
        guard !isRestartingThread, acceptsAttachments(attachments) else { return }
        if remoteCommand == nil { ensureHistory() }
        // A work thread held while the Mac is under pressure: writing here starts it (what's
        // held goes first; ChatSession+Pressure).
        if remoteCommand == nil, record.pressureHold != nil { releasePressureHold("Started now: you wrote here.") }
        if let remoteCommand {
            echoSent(raw, attachments: attachments)
            remoteCommand("send", ["text":.string(raw),"attachments":(try? .value(attachments)) ?? []]);return
        }
        let message = UserMessage(text: raw.trimmingCharacters(in: .whitespacesAndNewlines), attachments: attachments)
        guard !message.text.isEmpty || !attachments.isEmpty else { return }
        RuntimeHooks.clearSuggestions(self)
        RuntimeHooks.note("Sent a message in \u{201C}\(title)\u{201D}\(isRunning ? " while it worked" : "")")
        // Sending counts as activity (a reply in progress doesn't, so rows don't jump around).
        record.updatedAt = Date()
        // Writing in an archived chat brings it back.
        if record.archivedAt != nil { setArchived(false) }
        ensureChatFolderIfNeeded(for: message.text)
        // "!command" runs in the chat's folder instead of going to the agent.
        if message.text.hasPrefix("!"), attachments.isEmpty {
            runShell(String(message.text.dropFirst()).trimmingCharacters(in: .whitespaces))
            return
        }
        // While a turn is running, queue the message at the bottom of the chat and wait for
        // the user to decide what to do once the turn finishes (unless Auto-Resume is enabled).
        if isRunning {
            _ = appendUserItem(message, steered: true, sendNext: autoResumeQueued)
            onChange?(self)
            return
        }
        record.autoResumePausedReason = nil
        ensureChatFolderIfNeeded(for: message.text)
        switch record.backend {
        case .codex: codexSend(message)
        case .claude: claudeSend(message)
        case .gemini: geminiSend(message)
        }
    }

    /// Whether Auto-Resume is enabled for queued prompts in this session.
    var autoResumeQueued: Bool { record.autoResumeQueued == true }
    /// Non-nil when Auto-Resume paused instead of sending the next queued prompt.
    var autoResumePausedReason: String? { record.autoResumePausedReason }

    /// Adds a message directly to the waiting queue without starting a turn (even when idle).
    /// When `sendNext` is true while running (or Auto-Resume is enabled), arms it to auto-send.
    func enqueue(_ raw: String, attachments: [Attachment] = [], sendNext: Bool = false) {
        guard !isRestartingThread, acceptsAttachments(attachments) else { return }
        let message = UserMessage(text: raw.trimmingCharacters(in: .whitespacesAndNewlines), attachments: attachments)
        guard !message.text.isEmpty || !attachments.isEmpty else { return }
        let effectiveSendNext = sendNext || autoResumeQueued
        if let remoteCommand {
            if !autoResumeQueued, sendNext, var projected = projectedQueuedItems {
                for i in projected.indices { projected[i].sendNext = nil }
                projectedQueuedItems = projected
            }
            echoSent(raw, attachments: attachments, forceQueued: true, sendNext: effectiveSendNext)
            var body: [String: JSON] = ["text": .string(raw), "attachments": (try? .value(attachments)) ?? []]
            if sendNext { body["sendNext"] = .bool(true) }
            remoteCommand("enqueue", .object(body))
            return
        }
        ensureHistory()
        record.updatedAt = Date()
        if record.archivedAt != nil { setArchived(false) }
        if sendNext && !isRunning && !autoResumeQueued {
            RuntimeHooks.clearSuggestions(self)
            record.autoResumePausedReason = nil
            switch record.backend {
            case .codex: codexSend(message)
            case .claude: claudeSend(message)
            case .gemini: geminiSend(message)
            }
            return
        }
        if !autoResumeQueued && sendNext {
            for i in record.items.indices where record.items[i].kind == .user && record.items[i].queued == true {
                record.items[i].sendNext = nil
            }
        }
        _ = appendUserItem(message, steered: true, sendNext: effectiveSendNext)
        onChange?(self)
    }

    /// Queued user messages currently waiting at the bottom of this chat for the user's decision.
    /// Uses `projectedQueuedItems` from the daemon when connected so queued messages stay visible
    /// even after long turns push them past the 40-item tail window, plus any unconfirmed local echoes.
    var queuedItems: [DisplayItem] {
        if remoteCommand != nil, let projected = projectedQueuedItems {
            var seen = Set(projected.map(\.id))
            var result = projected
            for echo in sentEchoes where echo.item.queued == true && !seen.contains(echo.item.id) {
                let since = echo.sentAt.addingTimeInterval(-2)
                if !projected.contains(where: { $0.text == echo.item.text && ($0.timestamp ?? .distantFuture) >= since }) {
                    seen.insert(echo.item.id)
                    result.append(echo.item)
                }
            }
            return result
        }
        return record.items.filter { $0.kind == .user && $0.queued == true }
    }

    /// ⌘↩ while the agent works: stop what it's doing and take this message right away,
    /// leaving any other queued messages untouched.
    func sendNow(_ raw: String, attachments: [Attachment] = []) {
        guard !isRestartingThread, acceptsAttachments(attachments) else { return }
        if let remoteCommand {
            if isRunning { skipFinishedAlert = true }
            remoteCommand("sendNow", ["text": .string(raw), "attachments": (try? .value(attachments)) ?? []]); return
        }
        ensureHistory()
        let message = UserMessage(text: raw.trimmingCharacters(in: .whitespacesAndNewlines), attachments: attachments)
        guard !message.text.isEmpty || !attachments.isEmpty else { return }
        guard isRunning, !message.text.hasPrefix("!") else { return send(raw, attachments: attachments) }
        let item = appendUserItem(message, steered: true)
        pendingSendNowIDs = [item]
        stoppingToSend = true
        onChange?(self)
        switch record.backend {
        case .claude: claudeInterrupt()
        case .codex: codexInterrupt()
        case .gemini: geminiInterrupt()
        }
    }

    /// "Send" (when idle) or "Send Now" (while working: stops the active turn and sends this item).
    func sendQueuedNow(_ itemID: UUID) {
        guard !isRestartingThread else { return }
        if let remoteCommand {
            if isRunning { skipFinishedAlert = true }
            remoteCommand("sendQueuedNow", ["itemID": .string(itemID.uuidString)]); return
        }
        ensureHistory()
        guard record.items.contains(where: { $0.id == itemID && $0.kind == .user && $0.queued == true }) else { return }
        if !isRunning {
            dispatchQueuedItems([itemID])
            return
        }
        pendingSendNowIDs = [itemID]
        stoppingToSend = true
        switch record.backend {
        case .claude: claudeInterrupt()
        case .codex: codexInterrupt()
        case .gemini: geminiInterrupt()
        }
    }

    /// Combines all queued messages in order and sends them as one turn (stopping the current turn if running).
    func sendAllQueued() {
        guard !isRestartingThread, acceptsAttachments(queuedItems.flatMap { $0.attachments ?? [] }) else { return }
        if let remoteCommand {
            if isRunning { skipFinishedAlert = true }
            remoteCommand("sendAllQueued", [:]); return
        }
        ensureHistory()
        let ids = queuedItems.map(\.id)
        guard !ids.isEmpty else { return }
        if !isRunning {
            dispatchQueuedItems(ids)
            return
        }
        pendingSendNowIDs = ids
        stoppingToSend = true
        switch record.backend {
        case .claude: claudeInterrupt()
        case .codex: codexInterrupt()
        case .gemini: geminiInterrupt()
        }
    }

    /// Removes a single queued message without sending it (also used by Edit/Recall into composer).
    func removeQueued(_ itemID: UUID) {
        if let remoteCommand {
            projectedQueuedItems?.removeAll { $0.id == itemID }
            sentEchoes.removeAll { $0.item.id == itemID }
            record.items.removeAll { $0.id == itemID && $0.kind == .user && $0.queued == true }
            remoteCommand("removeQueued", ["itemID": .string(itemID.uuidString)])
            return
        }
        ensureHistory()
        record.items.removeAll { $0.id == itemID && $0.kind == .user && $0.queued == true }
        pendingSendNowIDs.removeAll { $0 == itemID }
        if let idx = pendingSteeringItems.firstIndex(of: itemID) {
            pendingSteeringItems.remove(at: idx)
            if idx < pendingSteering.count { pendingSteering.remove(at: idx) }
        }
        geminiQueue.removeAll { $0.item == itemID }
        onChange?(self)
    }

    /// Discards all waiting queued messages without sending them.
    func clearAllQueued() {
        record.autoResumePausedReason = nil
        if let remoteCommand {
            projectedQueuedItems = []
            sentEchoes.removeAll { $0.item.queued == true }
            record.items.removeAll { $0.kind == .user && $0.queued == true }
            remoteCommand("clearAllQueued", [:])
            return
        }
        ensureHistory()
        record.items.removeAll { $0.kind == .user && $0.queued == true }
        pendingSendNowIDs.removeAll()
        pendingSteering.removeAll()
        pendingSteeringItems.removeAll()
        geminiQueue.removeAll()
        onChange?(self)
    }

    /// Enables or disables Auto-Resume for queued prompts in this session.
    /// Turning it on arms all currently queued items if none are selected yet; turning it off clears selections.
    func setAutoResumeQueued(_ enabled: Bool) {
        guard !isRestartingThread else { return }
        record.autoResumeQueued = enabled ? true : nil
        record.autoResumePausedReason = nil
        if let remoteCommand {
            if var projected = projectedQueuedItems {
                if enabled {
                    if !projected.contains(where: { $0.sendNext == true }) {
                        for i in projected.indices { projected[i].sendNext = true }
                    }
                } else {
                    for i in projected.indices { projected[i].sendNext = nil }
                }
                projectedQueuedItems = projected
            }
            if enabled {
                let anySelected = record.items.contains { $0.kind == .user && $0.queued == true && $0.sendNext == true }
                if !anySelected {
                    for i in record.items.indices where record.items[i].kind == .user && record.items[i].queued == true {
                        record.items[i].sendNext = true
                    }
                }
            } else {
                for i in record.items.indices where record.items[i].kind == .user && record.items[i].queued == true {
                    record.items[i].sendNext = nil
                }
            }
            remoteCommand("setAutoResumeQueued", ["enabled": .bool(enabled)])
            return
        }
        ensureHistory()
        if enabled {
            let anySelected = record.items.contains { $0.kind == .user && $0.queued == true && $0.sendNext == true }
            if !anySelected {
                for i in record.items.indices where record.items[i].kind == .user && record.items[i].queued == true {
                    record.items[i].sendNext = true
                }
            }
        } else {
            for i in record.items.indices where record.items[i].kind == .user && record.items[i].queued == true {
                record.items[i].sendNext = nil
            }
        }
        onChange?(self)
    }

    /// Selects or deselects every waiting queued item for Auto-Resume.
    func setAllQueuedAutoSend(_ selected: Bool) {
        guard !isRestartingThread else { return }
        if selected { record.autoResumePausedReason = nil }
        if let remoteCommand {
            if var projected = projectedQueuedItems {
                for i in projected.indices { projected[i].sendNext = selected ? true : nil }
                projectedQueuedItems = projected
            }
            for i in record.items.indices where record.items[i].kind == .user && record.items[i].queued == true {
                record.items[i].sendNext = selected ? true : nil
            }
            remoteCommand("setAllQueuedAutoSend", ["selected": .bool(selected)])
            return
        }
        ensureHistory()
        for i in record.items.indices where record.items[i].kind == .user && record.items[i].queued == true {
            record.items[i].sendNext = selected ? true : nil
        }
        onChange?(self)
    }

    /// Reorders waiting queued messages in place while preserving non-queued transcript rows
    /// and any concurrently added queued messages not present in `orderedIDs`.
    func reorderQueued(_ orderedIDs: [UUID]) {
        guard orderedIDs.count > 1 else { return }
        func applyOrder(to list: [DisplayItem]) -> [DisplayItem] {
            var byID: [UUID: DisplayItem] = [:]
            for item in list { byID[item.id] = item }
            var seen = Set<UUID>()
            var result: [DisplayItem] = []
            result.reserveCapacity(list.count)
            for id in orderedIDs where seen.insert(id).inserted {
                if let item = byID[id] { result.append(item) }
            }
            for item in list where !seen.contains(item.id) {
                result.append(item)
            }
            return result
        }
        func reorderInRecord() {
            let indices = record.items.indices.filter { record.items[$0].kind == .user && record.items[$0].queued == true }
            guard indices.count > 1 else { return }
            let existing = indices.map { record.items[$0] }
            let reordered = applyOrder(to: existing)
            for (slot, item) in zip(indices, reordered) {
                record.items[slot] = item
            }
        }
        if let remoteCommand {
            if let projected = projectedQueuedItems {
                projectedQueuedItems = applyOrder(to: projected)
            }
            reorderInRecord()
            remoteCommand("reorderQueued", ["itemIDs": .array(orderedIDs.map { .string($0.uuidString) })])
            return
        }
        ensureHistory()
        reorderInRecord()
        onChange?(self)
    }

    /// Toggles auto-send on a queued message.
    /// When Auto-Resume is enabled, toggles only this item (allowing multi-select, even while idle).
    /// When Auto-Resume is off, arms at most one item for single-shot "Send Next" (or sends right away if idle).
    func toggleSendNext(_ itemID: UUID) {
        guard !isRestartingThread else { return }
        if let remoteCommand {
            if var projected = projectedQueuedItems, let idx = projected.firstIndex(where: { $0.id == itemID }) {
                let nextValue: Bool? = projected[idx].sendNext == true ? nil : true
                if !autoResumeQueued {
                    for i in projected.indices { projected[i].sendNext = nil }
                }
                projected[idx].sendNext = nextValue
                projectedQueuedItems = projected
                if nextValue == true { record.autoResumePausedReason = nil }
            }
            if let idx = record.items.firstIndex(where: { $0.id == itemID && $0.kind == .user && $0.queued == true }) {
                let nextValue: Bool? = record.items[idx].sendNext == true ? nil : true
                if !autoResumeQueued {
                    for i in record.items.indices where record.items[i].kind == .user && record.items[i].queued == true {
                        record.items[i].sendNext = nil
                    }
                }
                record.items[idx].sendNext = nextValue
                if nextValue == true { record.autoResumePausedReason = nil }
            }
            remoteCommand("toggleSendNext", ["itemID": .string(itemID.uuidString)])
            return
        }
        ensureHistory()
        guard let idx = record.items.firstIndex(where: { $0.id == itemID && $0.kind == .user && $0.queued == true }) else { return }
        if !autoResumeQueued && !isRunning {
            dispatchQueuedItems([itemID])
            return
        }
        let arming = record.items[idx].sendNext != true
        if !autoResumeQueued {
            for i in record.items.indices where record.items[i].kind == .user && record.items[i].queued == true {
                record.items[i].sendNext = nil
            }
        }
        record.items[idx].sendNext = arming ? true : nil
        if arming { record.autoResumePausedReason = nil }
        onChange?(self)
    }

    /// Clears `sendNext` on every waiting queued user message so none auto-continue
    /// without the user deciding how to respond (e.g. after a sidequest reports back).
    func disarmQueuedSendNext() {
        var changed = false
        for i in record.items.indices where record.items[i].kind == .user && record.items[i].queued == true && record.items[i].sendNext == true {
            record.items[i].sendNext = nil
            changed = true
        }
        if var projected = projectedQueuedItems {
            for i in projected.indices where projected[i].sendNext == true {
                projected[i].sendNext = nil
                changed = true
            }
            projectedQueuedItems = projected
        }
        if changed { onChange?(self) }
    }

    /// Removes and returns the next waiting automatic message (e.g. a finished sidequest report).
    func popPendingAutomaticMessage() -> PressureHold.Message? {
        guard var pending = record.pendingAutomaticMessages, !pending.isEmpty else { return nil }
        let first = pending.removeFirst()
        record.pendingAutomaticMessages = pending.isEmpty ? nil : pending
        return first
    }

    /// Inspects an assistant reply to decide whether it appears to need user input before Auto-Resume continues.
    nonisolated static func replyNeedsUserInput(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        // Interactive action buttons or A2UI surfaces explicitly ask the user to click or act.
        if trimmed.range(of: #"(?im)^[ \t]*`{3,}[ \t]*(actions|action|a2ui)\b"#, options: .regularExpression) != nil {
            return "Reply has actions for you"
        }
        // Strip fenced code blocks, inline code, markdown link URLs, and bare URLs so code/query strings don't look like questions.
        var prose = trimmed.replacingOccurrences(of: #"```[\s\S]*?(```|$)"#, with: "\n", options: .regularExpression)
        prose = prose.replacingOccurrences(of: #"`[^`\n]+`"#, with: "", options: .regularExpression)
        prose = prose.replacingOccurrences(of: #"\[([^\]]+)\]\([^)]+\)"#, with: "$1", options: .regularExpression)
        prose = prose.replacingOccurrences(of: #"https?://\S+"#, with: "", options: .regularExpression)

        // Examine the closing paragraph (ignoring empty lines and markdown dividers).
        let paragraphs = prose
            .components(separatedBy: "\n\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && $0 != "---" && $0 != "***" }
        guard let closing = paragraphs.last else { return nil }

        let closingLines = closing
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let trailingTrim = CharacterSet(charactersIn: " \t\"'”’)]*_~")
        if closingLines.contains(where: { line in
            let cleaned = line.trimmingCharacters(in: trailingTrim)
            return cleaned.hasSuffix("?")
        }) {
            return "Reply asked a question"
        }
        // Also catch questions followed by a brief parenthetical or trailing clarification in the last paragraph.
        if closing.range(of: #"\?([”’"'*_\]\s]|$)"#, options: .regularExpression) != nil {
            return "Reply asked a question"
        }

        let lower = closing.lowercased()
        let waitingCues = [
            "please confirm",
            "before i proceed",
            "before proceeding",
            "waiting for your",
            "need your input",
            "need your approval",
            "need your confirmation",
            "once you're signed in",
            "once you’re signed in",
            "once you've signed in",
            "once you’ve signed in",
            "once you're logged in",
            "once you’re logged in",
            "once you've logged in",
            "once you’ve logged in",
            "let me know when you're ready",
            "let me know when you’re ready",
            "let me know which",
            "let me know how you'd like",
            "let me know how you’d like",
            "let me know whether",
            "let me know if you want me to",
            "can you clarify",
            "could you clarify",
            "which would you prefer",
            "which do you prefer",
            "would you like me to",
            "reply to continue",
            "tell me which",
            "approve to continue",
        ]
        if waitingCues.contains(where: { lower.contains($0) }) {
            return "Reply needs your input"
        }
        return nil
    }

    /// Returns a human-readable pause reason if the turn that just ended needs the user's input.
    func lastTurnNeedsUserReason() -> String? {
        if isWaitingOnYou { return "Waiting for your approval or answer" }
        let lastUserIdx = record.items.lastIndex { $0.kind == .user && $0.queued != true }
        let tail = lastUserIdx.map { record.items.suffix(from: record.items.index(after: $0)) } ?? record.items[...]
        let assistantReplies = tail.filter { $0.kind == .assistant }
        for reply in assistantReplies.reversed() {
            if let reason = Self.replyNeedsUserInput(reply.text) {
                return reason
            }
        }
        return nil
    }

    /// Runs any waiting sidequest / automatic report first (overriding queued messages and
    /// pausing queued auto-send so the user can decide how to respond), then any item(s)
    /// explicitly requested via Send Now / ⌘↩ once a stopped turn ends, or (after a normal
    /// turn completion) the next queued item armed with "Send Next" / Auto-Resume.
    /// Manual Stop, errors, or turns that need the user leave queued items waiting.
    func dispatchPendingSendNowIfNeeded(allowSendNext: Bool = true) {
        let ids = pendingSendNowIDs
        pendingSendNowIDs.removeAll()
        guard !isRunning, !isRestartingThread else { return }
        if allowSendNext, let nextAuto = popPendingAutomaticMessage() {
            if autoResumeQueued {
                record.autoResumePausedReason = "Paused for incoming report"
            } else {
                disarmQueuedSendNext()
            }
            sendAutomatic(nextAuto)
            return
        }
        if !ids.isEmpty {
            record.autoResumePausedReason = nil
            dispatchQueuedItems(ids)
            return
        }
        if autoResumeQueued {
            guard let next = record.items.first(where: { $0.kind == .user && $0.queued == true && $0.sendNext == true }) else {
                if record.autoResumePausedReason != nil {
                    record.autoResumePausedReason = nil
                    onChange?(self)
                }
                return
            }
            guard allowSendNext else {
                record.autoResumePausedReason = "Paused after stop or error"
                onChange?(self)
                return
            }
            if let reason = lastTurnNeedsUserReason() {
                record.autoResumePausedReason = reason
                onChange?(self)
                return
            }
            record.autoResumePausedReason = nil
            dispatchQueuedItems([next.id])
            return
        }
        guard allowSendNext, !isWaitingOnYou else { return }
        if let next = record.items.first(where: { $0.kind == .user && $0.queued == true && $0.sendNext == true }) {
            dispatchQueuedItems([next.id])
        }
    }

    func dispatchQueuedItems(_ ids: [UUID]) {
        let idSet = Set(ids)
        let chosen = record.items.filter { $0.kind == .user && $0.queued == true && idSet.contains($0.id) }
        guard !chosen.isEmpty else { return }
        record.autoResumePausedReason = nil
        let text = chosen.map(\.text).filter { !$0.isEmpty }.joined(separator: "\n\n")
        let attachments = chosen.flatMap { $0.attachments ?? [] }
        guard acceptsAttachments(attachments) else { return }
        let single = chosen.count == 1 ? chosen[0] : nil
        record.items.removeAll { $0.kind == .user && $0.queued == true && idSet.contains($0.id) }
        pendingSteering.removeAll()
        pendingSteeringItems.removeAll()
        geminiQueue.removeAll { idSet.contains($0.item) }
        guard !text.isEmpty || !attachments.isEmpty else { onChange?(self); return }
        let message = UserMessage(text: text, attachments: attachments)
        RuntimeHooks.clearSuggestions(self)
        record.updatedAt = Date()
        if record.archivedAt != nil { setArchived(false) }
        switch record.backend {
        case .codex: codexSend(message)
        case .claude: claudeSend(message)
        case .gemini: geminiSend(message)
        }
        if let single, single.automatic != nil || single.detail != nil || single.sidequest != nil,
           let idx = record.items.lastIndex(where: { $0.kind == .user && $0.queued != true }) {
            if let automatic = single.automatic { record.items[idx].automatic = automatic }
            if let detail = single.detail { record.items[idx].detail = detail }
            if let sidequest = single.sidequest { record.items[idx].sidequest = sidequest }
            onChange?(self)
        }
    }

    /// Whether Stop has something to stop: a reply, or a "!" command.
    var canStop: Bool { isRunning || hasShellJobs }

    func interrupt() {
        if let remoteCommand {
            if isRunning { skipFinishedAlert = true }
            remoteCommand("stop", [:]); return
        }
        stopShellJobs()
        switch record.backend {
        case .codex: codexInterrupt()
        case .claude: claudeInterrupt()
        case .gemini: geminiInterrupt()
        }
    }

    /// Reconnect only this conversation. Never clears provider IDs or resends a prompt.
    func restartThread() async {
        guard !isRestartingThread, !awaitingHostResume else { return }
        isRestartingThread = true
        threadRestartStatus = nil
        defer { isRestartingThread = false; onChange?(self) }
        do {
            #if !CHATTERBOX_HEADLESS
            if remoteCommand != nil {
                let result = try await RuntimeClient.shared.request("restartThread", body: ["chatID": .string(id.uuidString)])
                threadRestartStatus = result["status"]?.string
                return
            }
            #endif
            ensureHistory()
            stopShellJobs()
            switch record.backend {
            case .claude: try claudeRestartThread()
            case .codex: try await codexRestartThread()
            case .gemini: try geminiRestartThread()
            }
            threadRestartStatus = "Thread restarted. History kept; send a message to continue."
        } catch {
            threadRestartStatus = "Couldn't restart: \(error.localizedDescription) History and draft are kept."
        }
    }

    func resolveApproval(_ itemID: UUID, _ decision: DisplayItem.ApprovalState) {
        if let remoteCommand {remoteCommand("approve",["itemID":.string(itemID.uuidString),"decision":.string(decision.rawValue)]);return}
        ensureHistory()
        if let item = record.items.first(where: { $0.id == itemID }),
           item.approvalState == .pending,
           item.isChatterboxApproval,
           let payload = item.requestID {
            resolveChatterboxApproval(itemID, payload: payload, decision: decision)
            return
        }
        switch record.backend {
        case .codex: codexResolveApproval(itemID, decision)
        case .claude: claudeResolveApproval(itemID, decision)
        case .gemini: geminiResolveApproval(itemID, decision)
        }
    }

    private func resolveChatterboxApproval(_ itemID: UUID, payload: JSON, decision: DisplayItem.ApprovalState) {
        if decision == .approved || decision == .approvedForSession {
            do {
                let summary = try RuntimeHooks.applyScopeApproval(payload)
                updateItem(itemID) { $0.approvalState = .approved }
                notice(summary)
            } catch {
                updateItem(itemID) { $0.approvalState = .expired }
                notice("Couldn't update scopes: \(error.localizedDescription)")
            }
        } else {
            updateItem(itemID) { $0.approvalState = .denied }
            notice("Scope change declined.")
        }
        onChange?(self)
    }

    /// Stamps the turn's final reply with how long it took, when that was long enough to matter.
    private func noteTurnDuration() {
        guard let started = record.turnStartedAt else { return }
        record.turnStartedAt = nil
        let seconds = Int(Date().timeIntervalSince(started))
        guard seconds >= 10,
              let index = record.items.lastIndex(where: { $0.kind == .assistant && $0.phase == .final }),
              record.items[index...].allSatisfy({ $0.kind != .user || $0.steered }) else { return }
        record.items[index].workedSeconds = seconds
    }

    /// "4m 12s", "1h 3m", "45s".
    static func durationText(_ seconds: Int) -> String {
        if seconds < 60 { return "\(seconds)s" }
        if seconds < 3600 { return "\(seconds / 60)m \(seconds % 60)s" }
        return "\(seconds / 3600)h \((seconds % 3600) / 60)m"
    }

    /// Answers a question card; nil means you skipped it.
    func answerQuestions(_ itemID: UUID, answers: [String: [String]]?) {
        if let remoteCommand {
            // Skipping sends no answers at all (older services couldn't read a null here).
            var body: [String: JSON] = ["itemID": .string(itemID.uuidString)]
            if let answers, let value = try? JSON.value(answers) { body["answers"] = value }
            remoteCommand("answer", .object(body)); return
        }
        ensureHistory()
        if let item = record.items.last(where: { $0.id == itemID }), let question = item.asyncQuestion {
            answerAsyncQuestion(item, question: question, answers: answers)
            return
        }
        switch record.backend {
        case .codex: codexAnswer(itemID, answers: answers)
        case .claude: claudeAnswer(itemID, answers: answers)
        case .gemini: geminiAnswer(itemID, answers: answers)
        }
    }

    /// Stops any agent process this chat owns, e.g. when the chat is deleted.
    func shutdown() {
        if let remoteCommand {remoteCommand("stop",[:]);return}
        interrupt()
        killShellJobs()
        claudeProcess?.terminate()
        claudeProcess = nil
        geminiProcess?.terminate()
        geminiProcess = nil
    }

    /// Sent through the background service: the message shows here at once, as typing does in
    /// a terminal, instead of after the service has added it and told the app (which waits on
    /// the agent starting). The service's own row replaces it when it arrives.
    func echoSent(_ raw: String, attachments: [Attachment], forceQueued: Bool = false, sendNext: Bool = false) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // "!" commands come back as a command row, not this message.
        guard !text.isEmpty || !attachments.isEmpty, !(text.hasPrefix("!") && attachments.isEmpty) else { return }
        let isQueued = forceQueued || isRunning
        let item = DisplayItem(kind: .user, text: text, queued: isQueued ? true : nil,
                               sendNext: (isQueued && sendNext) ? true : nil,
                               attachments: attachments.isEmpty ? nil : attachments, agent: record.backend)
        record.items.append(item)
        sentEchoes.append(SentEcho(item: item, sentAt: Date()))
    }

    /// After the service's copy of the chat comes in: echoes it now shows go; the rest stay at
    /// the end until it does (a refresh can arrive before the service has added them), for up
    /// to half a minute.
    func keepSentEchoes() {
        guard !sentEchoes.isEmpty else { return }
        let now = Date()
        // Oldest first, each of the service's rows standing for one sent message (the same
        // text sent twice shows twice).
        var unclaimed = Array(record.items.suffix(24))
        if let projectedQueuedItems {
            let ids = Set(unclaimed.map(\.id))
            unclaimed.append(contentsOf: projectedQueuedItems.filter { !ids.contains($0.id) })
        }
        sentEchoes.removeAll { echo in
            if now.timeIntervalSince(echo.sentAt) > 30 { return true }
            guard let index = Self.row(for: echo, in: unclaimed) else { return false }
            unclaimed.remove(at: index)
            return true
        }
        for echo in sentEchoes where !record.items.contains(where: { $0.id == echo.item.id }) { record.items.append(echo.item) }
    }

    /// The service's row for this message: the same text, from about when it was sent.
    private static func row(for echo: SentEcho, in items: [DisplayItem]) -> Int? {
        let since = echo.sentAt.addingTimeInterval(-2)
        return items.firstIndex { item in
            guard item.kind == .user, item.id != echo.item.id, item.text == echo.item.text else { return false }
            return (item.timestamp ?? .distantFuture) >= since
        }
    }

    @discardableResult
    func appendUserItem(_ message: UserMessage, steered: Bool = false, sendNext: Bool = false) -> UUID {
        // A message sent mid-turn waits until the agent picks it up (see ChatSession+Status).
        appendItem(DisplayItem(kind: .user, text: message.text, steered: steered, queued: steered ? true : nil,
                               sendNext: (steered && sendNext) ? true : nil,
                               attachments: message.attachments.isEmpty ? nil : message.attachments,
                               agent: record.backend))
    }

    /// Which agent each user message went to. Older rows didn't record it, so it's worked out
    /// from the agent-switch notes, walking back from the agent answering now.
    var agentsByItem: [UUID: Backend] { agents(forItemsFrom: 0) }

    /// The same, for the user messages from `start` on: walking back from the end, the tail
    /// alone gives the same answer.
    func agents(forItemsFrom start: Int) -> [UUID: Backend] {
        var result: [UUID: Backend] = [:]
        var current = record.backend
        for item in record.items[max(0, min(start, record.items.count))...].reversed() {
            let isOldSwitch = item.kind == .notice && item.text.hasPrefix("Switched to ")
            let isSwitch = item.isSettingsChange == true && Self.isAgentSwitchNote(item.text)
            if isOldSwitch || isSwitch {
                // Before this note, the other agent was answering.
                // Older rows didn't record their agent: before a switch to Codex it was Claude,
                // and before a switch to Claude or Gemini, most likely Codex.
                let toCodex = item.text.hasPrefix("Switched to Codex") || item.text.hasPrefix("Now using Codex")
                current = toCodex ? .claude : .codex
            }
            if item.kind == .user { result[item.id] = item.agent ?? current }
        }
        return result
    }

    /// Every attachment in this chat, for cleanup when the chat is deleted.
    var allAttachments: [Attachment] { record.items.flatMap { $0.attachments ?? [] } }

    func setTitleIfNeeded(_ message: UserMessage) {
        guard record.title == "New chat" else { return }
        let text = message.text.isEmpty ? message.attachments.map(\.name).joined(separator: ", ") : message.text
        let firstLine = text.split(separator: "\n").first.map(String.init) ?? text
        record.title = firstLine.count > 48 ? String(firstLine.prefix(47)) + "\u{2026}" : firstLine
    }

    // MARK: - Agent switching

    /// Switches which agent answers. Mid-chat, the incoming agent is handed a transcript of
    /// whatever it missed, since Claude and Codex keep separate histories.
    func setBackend(_ backend: Backend) {
        guard !isRestartingThread else { return }
        if let remoteCommand {remoteCommand("settings",["backend":.string(backend.rawValue)]);return}
        guard backend != record.backend else { pendingBackend = nil; return }
        // During a reply the switch waits for it to end (turnEnded), with the other agent's
        // model and effort, which are kept with that agent's settings meanwhile.
        guard !isRunning else { pendingBackend = backend; return }
        ensureHistory()
        pendingBackend = nil
        let leaving = record.backend
        if !record.items.isEmpty {
            let last = record.items.last?.id
            record.setSeenThrough(last, for: leaving)
            let seen = record.seenThrough(for: backend)
            let start = seen.flatMap { id in record.items.firstIndex { $0.id == id } }.map { $0 + 1 } ?? 0
            let transcript = Self.transcript(record.items[start...])
            record.pendingHandoff = transcript.isEmpty ? nil
                : Prompts.handoff(from: leaving.label, transcript: transcript, isWholeConversation: seen == nil,
                                  toolsUsed: Self.toolsUsed(record.items[start...]))
            if seen == nil, let context = record.parentContext {
                record.pendingHandoff = Prompts.parentContext(context.text) + (record.pendingHandoff.map { "\n\n" + $0 } ?? "")
            }
            noteMissingServers(used: record.items[start...], by: leaving, now: backend)
        }
        // The incoming agent may be picking up a thread from before the Brief changed: it gets
        // the Brief with the next message (a fresh thread has it in its instructions instead).
        if !(record.brief ?? "").isEmpty { record.sentBrief = nil }
        if backend == .codex, record.codex == nil {
            let defaults = AppPreferences.defaults
            record.codex = CodexSettings(
                folder: record.boundFolder ?? defaults.string(forKey: "codexFolder") ?? NSHomeDirectory(),
                canEdit: false,
                mode: record.isReadOnlySidechat ? PermissionModes.readOnlyMode(for: .codex) : PermissionModes.defaultCodex
            )
            record.codex?.model = defaults.string(forKey: "codexDefaultModel").flatMap { $0.isEmpty ? nil : $0 }
            record.codex?.effort = defaults.string(forKey: "codexDefaultEffort").flatMap { $0.isEmpty ? nil : $0 }
        }
        if backend == .gemini, record.gemini == nil {
            var gemini = GeminiSettings.newChat()
            if record.isReadOnlySidechat { gemini.mode = PermissionModes.readOnlyMode(for: .gemini) }
            record.gemini = gemini
        }
        if backend != .claude { record.bedrockModel = nil }
        record.activeBackend = backend
        // The incoming agent may not have seen the current tone.
        record.sentPersonality = nil
        noteSettingsChange(switchedAgent: true)
        onChange?(self)
    }

    /// The agent, model, and effort in words, e.g. "Claude · Opus 5.5 · Medium effort".
    var settingsDescription: String {
        let place = runMachine.map { " \u{00B7} on \($0.name)" } ?? ""
        if let bedrock = record.bedrockModel {
            let name = BedrockModels.shared.displayName(for: bedrock)
            let effort = BedrockModels.isClaudeModel(bedrock) && !record.effort.isEmpty ? " \u{00B7} \(RuntimePaths.effortLabel(record.effort)) effort" : ""
            return "Bedrock \u{00B7} \(name)\(effort)" + place
        }
        if let open = record.openModel { return "\(record.backend.label) \u{00B7} \(open) (open model)" + place }
        return agentSettingsDescription + place
    }

    private var agentSettingsDescription: String {
        switch record.backend {
        case .claude:
            let model = ClaudeModels.shared.info(record.model)
            let effort = record.effort.isEmpty ? "default effort" : "\(RuntimePaths.effortLabel(record.effort)) effort"
            return "Claude \u{00B7} \(model.displayName)" + (model.efforts.isEmpty ? "" : " \u{00B7} \(effort)") + (fastMode ? " \u{00B7} Fast mode" : "")
        case .codex:
            let models = CodexAppServer.shared.models
            let name = models.first { $0.model == record.codex?.model }?.displayName
                ?? models.first(where: \.isDefault).map { "\($0.displayName) (default)" } ?? "default model"
            let effort = record.codex?.effort.map { "\(RuntimePaths.effortLabel($0)) effort" } ?? "default effort"
            return "Codex \u{00B7} \(name) \u{00B7} \(effort) \u{00B7} \(record.codex?.fastMode == true ? "Fast mode" : "Standard speed")"
        case .gemini:
            let effort = record.gemini?.effort.map { "\(RuntimePaths.effortLabel($0)) effort" } ?? "default effort"
            return "Gemini \u{00B7} \(GeminiModels.shared.name(record.gemini?.model)) \u{00B7} \(effort)"
        }
    }

    /// Adds a line to the chat when the agent, model, or effort changes. Changes made in a row
    /// (a preset, dragging the effort slider) update the same line instead of adding more.
    /// Added when the agent changes: the transcript of what it missed goes with the next message.
    static let catchUpNote = " It'll be caught up with your next message."

    /// Whether a settings note marks a switch of agent (including the wording older chats used).
    static func isAgentSwitchNote(_ text: String) -> Bool {
        text.hasSuffix(catchUpNote) || text.hasSuffix(" It has been caught up on this chat.")
    }

    func noteSettingsChange(switchedAgent: Bool = false) {
        if hasMessages { ensureHistory() }
        guard record.items.contains(where: { $0.kind == .user }) else { return }
        let caughtUp = Self.catchUpNote
        if let last = record.items.indices.last, record.items[last].isSettingsChange == true {
            let wasSwitch = Self.isAgentSwitchNote(record.items[last].text)
            record.items[last].text = "Now using \(settingsDescription)." + (switchedAgent || wasSwitch ? caughtUp : "")
        } else {
            record.items.append(DisplayItem(kind: .notice, text: "Now using \(settingsDescription)." + (switchedAgent ? caughtUp : ""),
                                            isSettingsChange: true))
        }
    }

    /// A plain-text record of the conversation for handing it to another agent.
    /// The tools these rows used, by MCP server then the agent's own, with counts:
    /// "indesign MCP (set_text ×32, place_image ×14), Bash ×3". nil when none were recorded.
    static func toolsUsed(_ items: ArraySlice<DisplayItem>) -> String? {
        var servers: [String: [String: Int]] = [:], serverOrder: [String] = []
        var plain: [String: Int] = [:], plainOrder: [String] = []
        for item in items where item.kind == .tool {
            guard let tool = item.tool else { continue }
            if tool.hasPrefix("mcp:") {
                let parts = tool.dropFirst(4).split(separator: "/", maxSplits: 1).map(String.init)
                let server = parts.first ?? "?", name = parts.count > 1 ? parts[1] : ""
                if servers[server] == nil { serverOrder.append(server) }
                servers[server, default: [:]][name, default: 0] += 1
            } else {
                if plain[tool] == nil { plainOrder.append(tool) }
                plain[tool, default: 0] += 1
            }
        }
        func counted(_ name: String, _ n: Int) -> String { n > 1 ? "\(name) \u{00D7}\(n)" : name }
        let mcp = serverOrder.map { server in
            let tools = servers[server]!.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
            let shown = tools.prefix(6).map { counted($0.key, $0.value) } + (tools.count > 6 ? ["\(tools.count - 6) more"] : [])
            return "\(server) MCP (\(shown.joined(separator: ", ")))"
        }
        let own = plainOrder.sorted { plain[$0]! > plain[$1]! }.prefix(8).map { counted($0, plain[$0]!) }
        let all = mcp + own
        return all.isEmpty ? nil : all.joined(separator: ", ")
    }

    static func transcript(_ items: ArraySlice<DisplayItem>, limit: Int = 150_000) -> String {
        var parts: [String] = []
        for item in items {
            switch item.kind {
            case .user:
                var text = "User: " + item.text
                if let files = item.attachments, !files.isEmpty {
                    text += (item.text.isEmpty ? "" : "\n") + "[Attached: " + files.map { "\($0.name) (\($0.path))" }.joined(separator: ", ") + "]"
                }
                parts.append(text)
            case .assistant where item.phase == .final:
                parts.append("Assistant: " + item.text)
            case .plan:
                parts.append("Plan: " + item.planSteps.map { "[\($0.status)] \($0.step)" }.joined(separator: "; "))
            case .shell:
                parts.append("User ran: $ \(item.text)\n" + String((item.detail ?? "").suffix(4_000)))
            case .questions:
                let qa = (item.questions ?? []).map { q in
                    "Q: \(q.question) A: \((item.answers?[q.id] ?? ["(no answer)"]).joined(separator: ", "))"
                }
                parts.append("Assistant asked:\n" + qa.joined(separator: "\n"))
            case .image:
                let files = (item.attachments ?? []).map(\.path).joined(separator: ", ")
                parts.append("Assistant produced a file to look at" + (item.text.isEmpty ? "" : " (\(item.text))") + ": " + files)
            default:
                break
            }
        }
        let joined = parts.joined(separator: "\n\n")
        return joined.count > limit ? "(earlier messages omitted)\n\n" + String(joined.suffix(limit)) : joined
    }

    // MARK: - Settings

    /// Binds this chat to a folder. AppModel checks that no other chat owns it.
    func bindProject(_ folder: String) {
        guard folder != record.projectFolder else { return }
        record.projectFolder = folder
        record.convertedProjectFolder = nil
        record.studioWorkingFolder = nil
        if record.sidechatOf == nil { record.sidechatProjectFolder = nil }
        // A project chat isn't in a Studio.
        record.studioID = nil
        record.studioFolder = nil
        record.codex?.folder = folder
        claudeWorkingFolderChanged()
        geminiWorkingFolderChanged()
        onChange?(self)
    }

    /// Records the GitHub repo the folder's git remote points to.
    func updateGitHubRepo(from status: GitStatus?) {
        let repo = status?.remote(preferring: record.gitRemote)?.repo
        guard repo != record.githubRepo else { return }
        record.githubRepo = repo
        onChange?(self)
    }

    func setGitRemote(_ name: String) {
        record.gitRemote = name
        updateGitHubRepo(from: GitStatusStore.shared.status(for: record.projectFolder))
        onChange?(self)
    }

    /// Original project secret scope only while this thread still works in that folder.
    var convertedProjectScope: String? {
        record.convertedProjectFolder.flatMap { RuntimePaths.normalize($0) == RuntimePaths.normalize(workingFolder) ? $0 : nil }
    }

    /// Moves this chat into a Studio, where it works in the Studio's folder, or out of one
    /// with nil. A project chat leaves its project.
    func setStudio(_ studio: Studio?, keepingFolder: String? = nil, convertedProject: String? = nil) {
        guard studio?.id != record.studioID || keepingFolder != record.studioWorkingFolder else { return }
        let previousFolder = workingFolder
        if let original = record.convertedProjectFolder,
           studio.map({ RuntimePaths.normalize($0.folder) }) != RuntimePaths.normalize(original) {
            record.convertedProjectFolder = nil
        }
        record.studioWorkingFolder = studio == nil ? nil : keepingFolder
        if let convertedProject { record.convertedProjectFolder = convertedProject }
        record.studioID = studio?.id
        record.studioFolder = studio?.folder
        if studio != nil {
            record.projectFolder = nil
            record.githubRepo = nil
        }
        let folder = record.boundFolder ?? AppPreferences.defaults.string(forKey: "codexFolder") ?? NSHomeDirectory()
        record.codex?.folder = folder
        if RuntimePaths.normalize(previousFolder) != RuntimePaths.normalize(folder) {
            if record.sidechatOf == nil { record.sidechatProjectFolder = nil }
            claudeWorkingFolderChanged()
            geminiWorkingFolderChanged()
        }
        onChange?(self)
    }

    func unbindProject() {
        guard record.projectFolder != nil else { return }
        record.projectFolder = nil
        record.githubRepo = nil
        claudeWorkingFolderChanged()
        geminiWorkingFolderChanged()
        onChange?(self)
    }

    /// The active agent's permission mode. Regular Sidechats stay in Planning mode.
    var mode: PermissionMode {
        if record.isReadOnlySidechat {
            return PermissionModes.sidechatPermission
        }
        switch record.backend {
        case .codex: return PermissionModes.mode(record.codex?.modeID ?? PermissionModes.defaultCodex, for: .codex)
        case .claude: return PermissionModes.mode(record.claudeModeID, for: .claude)
        case .gemini: return PermissionModes.mode(geminiModeID, for: .gemini)
        }
    }

    /// Sets the permission mode for the active agent. Takes effect right away, even mid-turn.
    func setMode(_ id: String) {
        if record.isReadOnlySidechat {
            // Planning Sidechats ignore escalation so the project folder stays protected.
            if record.backend == .codex { record.codex?.canEdit = false }
            onChange?(self)
            return
        }
        if let remoteCommand {remoteCommand("settings",["mode":.string(id)]);return}
        switch record.backend {
        case .claude:
            record.claudeMode = id
            claudeApplyPermissionMode()
        case .codex:
            record.codex?.mode = id
        case .gemini:
            if record.gemini == nil { record.gemini = GeminiSettings.newChat() }
            record.gemini?.mode = id
            geminiApplySettings()
        }
        onChange?(self)
    }

    var tags: [String] { record.tags ?? [] }

    func toggleTag(_ tag: String) {
        var tags = self.tags
        if let index = tags.firstIndex(where: { $0.caseInsensitiveCompare(tag) == .orderedSame }) {
            tags.remove(at: index)
        } else {
            tags.append(tag)
        }
        record.tags = tags.isEmpty ? nil : tags
        onChange?(self)
    }

    /// Assigns (or clears with nil) the superficial sidebar category for a standalone Chat.
    /// Never moves or alters the chat's folder or running agent session.
    func setChatCategory(_ id: UUID?) {
        guard record.chatCategoryID != id else { return }
        record.chatCategoryID = id
        onChange?(self)
    }

    /// Whether this session is a standalone Chat (not in a Hub, Space, Project, Studio, Agent, or child thread).
    var isStandaloneChat: Bool {
        record.agentID == nil
            && record.studioID == nil
            && record.hubID == nil
            && record.projectFolder == nil
            && record.worktreeOf == nil
            && record.sidechatOf == nil
            && record.sidechatProjectFolder == nil
            && record.sidequestOf == nil
            && record.workOf == nil
            && record.automationID == nil
    }

    /// Lazily creates `~/Chatterbox/Chats/<YYYY-MM-DD-slug>/` on a fresh standalone Chat's first message
    /// so generated files stay tidy inside Chatterbox without touching existing chats or creating empty folders.
    @discardableResult
    func ensureChatFolderIfNeeded(for text: String, in root: URL = RuntimePaths.chatsDirectory) -> String? {
        if let existing = record.chatFolder, !existing.isEmpty { return existing }
        guard isStandaloneChat, record.boundFolder == nil, !hasMessages else { return nil }
        // Respect an explicit custom Codex folder if the user picked one before sending.
        if let codexFolder = record.codex?.folder, !codexFolder.isEmpty {
            let defaultFolder = AppPreferences.defaults.string(forKey: "codexFolder") ?? NSHomeDirectory()
            if RuntimePaths.normalize(codexFolder) != RuntimePaths.normalize(defaultFolder),
               RuntimePaths.normalize(codexFolder) != RuntimePaths.normalize(NSHomeDirectory()) {
                return nil
            }
        }
        guard let folder = ChatFolders.createFolder(title: title, firstMessage: text, id: id, date: record.createdAt, in: root) else {
            return nil
        }
        record.chatFolder = folder
        if record.codex != nil { record.codex?.folder = folder }
        onChange?(self)
        return folder
    }

    func setArchived(_ archived: Bool) {
        if archived, record.isMainChatterboxThread { return }
        if let remoteCommand {
            remoteCommand("archive",["archived":.bool(archived)])
            // Show it now rather than after the service's round trip, which can take seconds
            // when it's busy; its next update confirms (or, if the command failed, restores) it.
            record.archivedAt = archived ? Date() : nil
            return
        }
        record.archivedAt = archived ? Date() : nil
        // Archiving a Space's main thread ends that; bringing it back doesn't undo it.
        if archived { record.mainSince = nil; record.mainPending = nil; record.freshStart = nil }
        onChange?(self)
    }

    func setPersonality(_ personality: Personality) {
        if let remoteCommand {remoteCommand("settings",["personality":.string(personality.rawValue)]);return}
        record.personality = personality
        onChange?(self)
    }

    func setModel(_ model: String) {
        if let remoteCommand {remoteCommand("settings",["model":.string(model)]);return}
        let wasBedrock = record.bedrockModel != nil
        guard model != record.model || wasBedrock else { return }
        record.bedrockModel = nil
        record.model = model
        let efforts = ClaudeModels.shared.info(model).efforts
        if !record.effort.isEmpty, !efforts.contains(record.effort) { record.effort = "" }
        if wasBedrock || record.claudeFastMode == true { restartClaudeForNewTools() } else { claudeApplyModel() }
        if record.backend == .claude { noteSettingsChange() }
        onChange?(self)
    }

    func setEffort(_ effort: String) {
        if let remoteCommand {remoteCommand("settings",["effort":.string(effort)]);return}
        guard effort != record.effort else { return }
        record.effort = effort
        claudeApplyEffort()
        if record.backend == .claude { noteSettingsChange() }
        onChange?(self)
    }

    // MARK: - Display items

    @discardableResult
    func appendItem(_ item: DisplayItem) -> UUID {
        ensureHistory()
        record.items.append(item)
        return item.id
    }

    func updateItem(_ id: UUID, _ change: (inout DisplayItem) -> Void) {
        ensureHistory()
        guard let index = record.items.lastIndex(where: { $0.id == id }) else { return }
        change(&record.items[index])
    }

    func notice(_ text: String) {
        ensureHistory()
        record.items.append(DisplayItem(kind: .notice, text: text))
    }

    func markRunningToolsFailed() {
        for index in record.items.indices where record.items[index].kind == .tool && record.items[index].toolState == .running {
            record.items[index].toolState = .failed
        }
    }

    func expirePendingApprovals() {
        for index in record.items.indices where record.items[index].approvalState == .pending && !record.items[index].isChatterboxApproval {
            record.items[index].approvalState = .expired
        }
    }
}

/// Per-response bookkeeping that maps streamed block indexes to transcript rows.
struct ResponseRender: Codable, Equatable {
    var itemForIndex: [Int: UUID] = [:]
    var textItems: [UUID] = []
}

extension ChatSession {
    /// A Sidechat of `parent`: a temporary chat in the same folder, with its own history, under
    /// its original parent (`anchor`); the same for the app and the background service.
    static func sidechatRecord(of parent: ChatSession, anchor: ChatSession, number: Int) -> ConversationRecord {
        var record = ConversationRecord(model: parent.record.model, effort: parent.record.effort, personality: parent.record.personality)
        record.title = (number == 1 ? "Sidechat" : "Sidechat \(number)") + " \u{00B7} "
            + (anchor.record.projectFolder != nil ? anchor.projectName : anchor.title)
        record.sidechatOf = anchor.id
        record.sidechatFolder = parent.workingFolder
        record.sidechatProjectFolder = parent.record.sidechatProjectFolder ?? parent.convertedProjectScope ?? parent.record.worktreeOf ?? parent.record.projectFolder
        record.activeBackend = parent.record.backend
        record.claudeFastMode = parent.record.claudeFastMode
        // Regular Sidechats share the parent's folder, so keep them read-only / planning-only
        // across every provider; they can inspect code and draft plans to send upstream.
        record.claudeMode = PermissionModes.readOnlyMode(for: .claude)
        record.claudeCanEdit = false
        record.tags = parent.record.tags
        record.studioID = parent.record.studioID
        record.studioFolder = parent.record.studioFolder
        record.codex = parent.record.codex
        record.codex?.threadId = nil
        record.codex?.forkFrom = nil
        record.codex?.sentRoute = nil
        record.codex?.folder = parent.workingFolder
        record.codex?.canEdit = false
        record.codex?.mode = PermissionModes.readOnlyMode(for: .codex)
        if var gemini = parent.record.gemini {
            gemini.sessionId = nil
            gemini.mode = PermissionModes.readOnlyMode(for: .gemini)
            record.gemini = gemini
        }
        record.prepareParentContext(from: parent)
        return record
    }
}

extension ConversationRecord {
    /// At creation only. Recent conversation is bounded so starting a child stays cheap;
    /// captured paths and the parent's Brief survive even when its UI history is unloaded.
    @MainActor mutating func prepareParentContext(from parent: ChatSession) {
        // Automation runs and work threads start with what they're for, not the transcript.
        guard automationID == nil, workOf == nil else { return }
        parent.ensureHistory()
        let limit = 24_000
        var recent: [String] = []
        var remaining = limit
        var omitted = false
        for item in parent.record.items.reversed() {
            let text = ChatSession.transcript([item][...], limit: 8_000)
            guard !text.isEmpty else { continue }
            guard text.count + 2 <= remaining else { omitted = true; break }
            recent.append(text)
            remaining -= text.count + 2
        }
        var sections = ["Source: \(parent.title)\nSession: \(parent.id.uuidString)\nAgent: \(parent.record.backend.label)\nWorking folder: \(parent.workingFolder)"]
        if let brief = parent.record.brief, !brief.isEmpty { sections.append("Session brief:\n" + String(brief.prefix(6_000))) }
        // A fresh sidechat may itself start a child before it has messages. Preserve its
        // inherited context, with a fixed budget rather than recursively copying histories.
        if let inherited = parent.record.parentContext {
            sections.append("Earlier parent context (excerpt):\n" + String(inherited.text.suffix(6_000)))
        }
        if let tools = ChatSession.toolsUsed(parent.record.items.suffix(120)) { sections.append("Tools used: \(tools)") }
        sections.append("Recent conversation\(omitted ? " (earlier messages omitted)" : ""):\n" + (recent.isEmpty ? "(No messages yet.)" : recent.reversed().joined(separator: "\n\n")))
        if parent.isRunning { sections.append("The source session is still working. Its current task may be unfinished; do not assume it completed.") }
        let context = ParentContext(sourceID: parent.id, sourceTitle: parent.title, sourceBackend: parent.record.backend,
                                    capturedAt: Date(), text: sections.joined(separator: "\n\n"))
        parentContext = context
        pendingHandoff = sidequestOf == nil ? Prompts.parentContext(context.text)
            : Prompts.sidequestStart(from: context.sourceBackend.label, to: backend, chat: context.sourceTitle, transcript: context.text)
    }
}

/// Which transcript rows are questions or approvals, for the first `count` rows.
struct RequestRowCache {
    var count = 0
    var firstID: UUID?
    var rows: [Int] = []
    var ids: [UUID] = []
}

/// A message shown before the background service has it in the chat (ChatSession.echoSent).
struct SentEcho {
    var item: DisplayItem
    var sentAt: Date
}
