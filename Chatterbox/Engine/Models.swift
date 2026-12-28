import Foundation

enum Personality: String, Codable, CaseIterable, Identifiable {
    case friendly, pragmatic, neutral
    var id: String { rawValue }
    var label: String {
        switch self {
        case .friendly: "Friendly"
        case .pragmatic: "Pragmatic"
        case .neutral: "Neutral"
        }
    }
}

/// Per-chat settings for the Codex backend. Codex keeps the conversation history itself.
struct CodexSettings: Codable, Equatable {
    var threadId: String?
    /// nil means Codex's own default model.
    var model: String?
    var effort: String?
    /// Optional so chats saved before the Fast mode control still decode.
    var fastMode: Bool? = nil
    var folder: String
    /// Older setting, used when `mode` is unset: true meant workspace-write.
    var canEdit: Bool
    /// One of `PermissionModes.codex`.
    var mode: String?
    /// A forked chat's source thread: Codex branches it on the next message.
    var forkFrom: String?
    /// Retired (EasyCLIProxy was removed 2026-12-09; Codex always connects directly). Kept so
    /// older chats still decode.
    var route: String? = nil
    /// The connection this chat's agent was last told about, so a switch is announced once.
    var sentRoute: String? = nil

    var modeID: String { mode ?? (canEdit ? "ask" : "readOnly") }
}

/// Per-chat settings for Gemini (Antigravity CLI, `agy acp`). agy keeps the history itself,
/// under `sessionId`. The folder is the chat's working folder, as for Claude.
struct GeminiSettings: Codable, Equatable {
    var sessionId: String?
    /// A model from agy's list ("gemini-4-neon"); nil means agy's default.
    var model: String?
    /// agy's thought level: low, medium, high or xhigh; nil means its default.
    var effort: String?
    /// One of `PermissionModes.gemini`.
    var mode: String?
    /// Cumulative inline media bytes sent into `sessionId` (resets on a new or forked session).
    var inlineMediaBytes: Int? = nil
    /// Set when agy rejects a turn for exceeding its 24 MiB inline media cap on `sessionId`.
    var mediaBudgetExceeded: Bool? = nil

    /// A chat's first Gemini settings, from Settings' defaults.
    static func newChat() -> GeminiSettings {
        let defaults = AppPreferences.defaults
        return GeminiSettings(model: defaults.string(forKey: "geminiDefaultModel").flatMap { $0.isEmpty ? nil : $0 },
                              effort: defaults.string(forKey: "geminiDefaultEffort").flatMap { $0.isEmpty ? nil : $0 },
                              mode: PermissionModes.defaultGemini)
    }
}

/// One question an agent asks you: from Claude Code's AskUserQuestion tool or Codex's
/// request_user_input. Answered in a card, one question at a time.
struct AgentQuestion: Codable, Equatable, Hashable, Identifiable {
    struct Option: Codable, Equatable, Hashable {
        var label: String
        var detail: String
    }
    var id: String
    var header: String
    var question: String
    var options: [Option]
    var multiSelect: Bool
    var isSecret: Bool
}

struct PlanStep: Codable, Equatable, Hashable {
    var step: String
    var status: String // pending | in_progress | completed
}

/// One row in the transcript. The API history is stored separately; this is only what the user sees.
struct DisplayItem: Identifiable, Codable, Equatable {
    enum Kind: String, Codable { case user, assistant, thought, tool, plan, notice, approval, image, questions, shell }
    /// Assistant text is either narration mid-task (commentary) or the reply that ends a turn (final).
    enum Phase: String, Codable { case streaming, commentary, final }
    enum ToolState: String, Codable { case running, done, failed }
    enum ApprovalState: String, Codable { case pending, approved, approvedForSession, denied, expired }

    var id = UUID()
    var kind: Kind
    /// Older transcript rows have no recorded time; decoding leaves those unknown.
    var timestamp: Date? = Date()
    var text: String = ""
    var phase: Phase = .final
    var steered = false
    /// A steered message the agent hasn't picked up yet. Optional so older chats still load.
    var queued: Bool?
    /// Armed by the user to auto-send as soon as the current turn finishes (without interrupting it).
    var sendNext: Bool? = nil
    var toolState: ToolState = .running
    var planSteps: [PlanStep] = []
    /// Approval rows: extra detail (command, files), the pending server request, and its outcome.
    var detail: String?
    var requestID: JSON?
    var approvalState: ApprovalState?
    /// Files attached to a user message.
    var attachments: [Attachment]?
    /// The agent a user message was sent to. Older rows leave it unset.
    var agent: Backend?
    /// On a turn's final reply: how long the turn took, shown as "Worked for 4m 12s".
    var workedSeconds: Int?
    /// Notices marking a change of agent, model, or effort. Back-to-back changes share one.
    var isSettingsChange: Bool?
    /// Tool rows: which tool ran, for the tools-used line in handoffs. "mcp:<server>/<tool>"
    /// for an MCP tool, else the agent's own name for it ("Bash", "shell"). Older rows have none.
    var tool: String?
    /// Question rows: what the agent asked, and your answers by question id once sent.
    struct AsyncQuestion: Codable, Equatable {
        let callID: String
        let threadID: String
        let turnID: String
        var state: Companion.AsyncQuestionState
    }
    var asyncQuestion: AsyncQuestion?
    var questions: [AgentQuestion]?
    var answers: [String: [String]]?
    /// Approval rows: which buttons to show. nil is the usual Allow / Allow for This Chat / Deny.
    var approvalStyle: ApprovalStyle?
    /// A user row Chatterbox sent on its own (a sidequest's result), shown by its label in `detail`.
    var automatic: Bool?
    /// In the chat a sidequest (or a work thread) came from: the one this row starts or brings back.
    var sidequest: UUID?
    /// On a final reply: media its turn made or linked (TurnOutputs), shown under it even
    /// when the reply doesn't name them. Web media are local copies in the Reply Media cache.
    var made: [String]?

    enum ApprovalStyle: String, Codable { case plan, scope }

    /// Approvals owned by Chatterbox itself (e.g. Agent scope changes) rather than a live provider
    /// subprocess pipe: they stay pending across turn boundaries until Shelby clicks Allow or Deny.
    var isChatterboxApproval: Bool {
        approvalStyle == .scope || requestID?["chatterboxApproval"]?.string != nil
    }
}

/// Bounded display data for navigation. Never used as provider history or saved over a chat.
struct SessionListSummary: Codable, Equatable {
    var preview: String?
    var reply: String?
    var action: String?
    var lastNotice: String?
    var messageCount: Int
    var thumbnailPath: String?
    var imageDate: Date?
}

/// Everything persisted for a conversation.
struct ConversationRecord: Codable {
    var id = UUID()
    var title = "New chat"
    var createdAt = Date()
    /// Set when the chat is archived: hidden from the main lists, but kept intact.
    var archivedAt: Date?
    var updatedAt = Date()
    /// Claude Code `--model` value: an alias ("opus", "default") or a full model id.
    var model: String
    /// Claude Code effort level; empty means the model's default.
    var effort: String
    /// Session-local Claude Fast preference; absent in older chats means standard speed.
    var claudeFastMode: Bool? = nil
    var personality: Personality
    /// The personality most recently sent to the agent, so it's re-sent only when it changes.
    var sentPersonality: Personality?
    /// Which version of the app's agent instructions this chat has seen (see Prompts).
    var instructionsVersion: Int?
    /// Your every-chat instructions as last given to this chat's agent.
    var sentUserInstructions: String?
    /// The saved secrets this chat was last told about (names and notes, not values).
    var sentSecretsKey: String?
    /// "Use agent computer" (see ChatComputer), and whether the agent was told it's on.
    var useComputer: Bool?
    var sentComputerNote: Bool?
    /// Where this chat's agent runs: nil is this Mac, "pc" is Shelby-PC (see RemoteMachine).
    var runOn: String?
    /// The chat's workspace folder on that machine, named once so a renamed chat keeps it.
    var remoteFolder: String?
    /// An open-weight model from the PC's Ollama, used instead of the agent's own models.
    var openModel: String?
    /// An Amazon Bedrock model ID (Claude natively via `CLAUDE_CODE_USE_BEDROCK=1`, or any
    /// other Bedrock model through `BedrockBridge`). Optional so older records decode cleanly.
    var bedrockModel: String?
    /// The Studio's instructions as last given to this chat's agent.
    var sentStudioInstructions: String?
    /// Snapshot key of the Context Tags catalog last sent to this session.
    var sentTagsKey: String?
    /// Snapshot key of the Hub routing catalog last sent to this session.
    var sentHubKey: String?
    /// The session's Brief: its assignment, the tools to use, the key files. Both agents get
    /// it (see Prompts.brief); `sentBrief` is the version the agent answering now has.
    var brief: String?
    var sentBrief: String?
    /// Set on a forked chat: the next Claude Code session branches off `claudeSessionID`
    /// instead of continuing it, so the original chat is left as it was.
    var claudeForkPending: Bool?
    /// The chat this one was forked from.
    var forkedFrom: UUID?
    /// Remote Control for this chat, overriding the setting; nil follows the setting.
    var remoteControl: Bool?
    /// Claude Code's tasks for this session, shown as the plan (see ChatSession+Tasks).
    var claudeTasks: [ClaudeTask]?
    var items: [DisplayItem] = []
    /// The Claude Code session this chat continues, so it survives app restarts.
    var claudeSessionID: String?
    /// Codex settings, present once this chat has used Codex. Kept when switching back to
    /// Claude so the Codex thread can resume.
    var codex: CodexSettings?
    /// Gemini's settings, once the chat has used Gemini. Optional so older chats still decode.
    var gemini: GeminiSettings?
    /// Which agent answers next. Older records leave this unset: Codex if `codex` exists.
    var activeBackend: Backend?

    /// The project folder this chat is bound to. At most one chat per folder.
    var projectFolder: String?
    /// A git worktree of another project: that project's folder, and the worktree's branch.
    /// Listed under its project in the sidebar.
    var worktreeOf: String?
    var worktreeBranch: String?
    /// A temporary independent conversation sharing its parent's working folder.
    var sidechatOf: UUID?
    /// Saved once at creation, independently of the child's messages and provider threads.
    var parentContext: ParentContext?
    /// A sidequest (a Sidechat on the other agent): the chat its answer goes back to, the task
    /// it was sent on, and the last reply already sent back (see ChatSession+Sidequest).
    var sidequestOf: UUID?
    var sidequestTask: String?
    var sidequestReturned: UUID?
    /// A sidequest sent to Shelby-PC ("do that on the PC"): it runs there on the session's own
    /// agent, and its files come back to the Mac before its answer does.
    var pcErrand: Bool?
    /// Set on a project's Automation thread: the automation it runs (see ProjectAutomations).
    var automationID: UUID?
    /// Set on a Hub Agent's persistent chat and its automation sidequest runs.
    var agentID: UUID? = nil
    /// A work thread (plans/work-threads.md): the front thread it reports to, the last reply
    /// already reported, and when it last reported by itself (`work report`), so the reply
    /// that ends that turn isn't sent again (see ChatSession+Work).
    var workOf: UUID?
    var workReported: UUID?
    var workReportedAt: Date?
    /// When its last turn ended, so a `work report` can be placed in a turn.
    var workTurnEndedAt: Date?
    /// Set when a turn ended with background work still running (the agent picks up when it
    /// finishes, so that reply was progress, not the result), and refreshed while anything
    /// runs: the work thread is still working, and reports after a turn ends with nothing
    /// running, or once it's been idle for `ChatSession.workIdleReport` past this.
    var workPendingSince: Date?
    /// A work thread held back while the Mac is under pressure (ChatSession+Pressure): what
    /// Chatterbox would have sent it, sent once the Mac is calm enough.
    var pressureHold: PressureHold?
    /// Automatic incoming messages (such as a finished sidequest or work-thread report) waiting
    /// for the current turn to finish before being sent through. Delivered ahead of any queued
    /// user messages, disarming queued auto-send so the user can decide how to respond.
    var pendingAutomaticMessages: [PressureHold.Message]?
    /// When true, selected queued prompts (`sendNext == true`) automatically dispatch one by one
    /// as each turn finishes, pausing if a turn ends needing the user's input.
    var autoResumeQueued: Bool? = nil
    /// Set when Auto-Resume paused instead of dispatching the next queued prompt (cleared on the next turn).
    var autoResumePausedReason: String? = nil
    var sidechatFolder: String?
    /// Parent project scope for existing project-only secrets; no new access is granted.
    var sidechatProjectFolder: String?
    /// Original project identity for converted roots and their nested worktrees.
    /// Secret access is retained only while the working folder still matches.
    var convertedProjectFolder: String?
    /// The Studio this chat belongs to, and that Studio's folder, which the chat works in.
    /// The folder is kept here too so the chat can start its agent without looking it up.
    var studioID: UUID?
    var studioFolder: String?
    /// Optional working folder retained when joining an existing Studio.
    var studioWorkingFolder: String?
    /// The Hub this Hub-root session belongs to, and that Hub's root folder (`~/Chatterbox/Hubs/<Name>`
    /// or `~/Chatterbox/Tags/<slug>`). Spoke threads leave these nil and resolve their Hub dynamically.
    var hubID: UUID?
    var hubFolder: String?
    /// Dedicated folder for a standalone Chat (`~/Chatterbox/Chats/<YYYY-MM-DD-slug>/`), created lazily
    /// on its first message so generated files stay tidy without injecting any Hub/Tag prompts.
    var chatFolder: String?
    /// Superficial sidebar category ID for grouping standalone Chats visually (nil = Uncategorized).
    var chatCategoryID: UUID?
    /// Set on a Space's main thread (SpaceMain): when it was made that. The newest one counts.
    var mainSince: Date?
    /// A thread opened in a Space without any: its first message makes it the main one.
    var mainPending: Bool?
    /// STATUS.md as this main thread's last reply left it, so a change by something else is noticed.
    var statusSeen: String?
    /// Start Fresh, in progress or failed, on a main thread.
    var freshStart: FreshStart?
    /// The thread that took over from this one (Start Fresh).
    var continuedIn: UUID?
    /// "owner/name" of the GitHub repo the project folder's remote points to. Read from
    /// git, not set by hand; kept here so the sidebar and "From GitHub" can find it.
    var githubRepo: String?
    /// Which remote to use when the folder has more than one on GitHub.
    var gitRemote: String?
    /// The GitHub issue this chat is working on, shown in the toolbar. Set by "Work on This".
    var currentIssue: CurrentIssue?
    /// A friendlier name for the project ("Tracker Trapper" for tracker-trapper). The folder isn't renamed.
    var projectNickname: String?
    /// Labels for sorting projects, shown as pills in the sidebar.
    var tags: [String]?
    /// Older setting, used when `claudeMode` is unset: true meant accept edits.
    var claudeCanEdit: Bool?
    /// Claude Code permission mode, one of `PermissionModes.claude`.
    var claudeMode: String?

    var claudeModeID: String { claudeMode ?? (claudeCanEdit == true ? "acceptEdits" : "default") }

    /// The last transcript row each agent has seen, so switching agents can hand over
    /// just the part of the conversation the new one missed.
    var claudeSeenThrough: UUID?
    var codexSeenThrough: UUID?
    var geminiSeenThrough: UUID?
    /// Transcript of what the incoming agent missed, delivered with its next message.
    var pendingHandoff: String?
    /// When the reply in progress started, so its running time survives a restart.
    var turnStartedAt: Date?
    /// When each of the latest 500 turns started, for sorting by how active a chat is.
    var turnDates: [Date]?
    /// Exact completion times; optional for conversations saved before the activity timeline.
    var turnCompletions: [Companion.TurnCompletion]?
    /// Context usage per agent ("claude"/"codex") as last reported, so the meter shows at once.
    var savedContext: [String: ContextUsage]?
    /// "!" commands you ran and their output, delivered with your next message to the agent.
    var pendingShellContext: String?
    /// In-place edits the user made to ```draft / ```email cards, delivered to the agent on the next turn.
    var pendingDraftEdits: [PendingDraftEdit]?

    var backend: Backend { activeBackend ?? (codex == nil ? .claude : .codex) }

    /// The last row each agent saw.
    func seenThrough(for backend: Backend) -> UUID? {
        switch backend {
        case .claude: claudeSeenThrough
        case .codex: codexSeenThrough
        case .gemini: geminiSeenThrough
        }
    }
    mutating func setSeenThrough(_ id: UUID?, for backend: Backend) {
        switch backend {
        case .claude: claudeSeenThrough = id
        case .codex: codexSeenThrough = id
        case .gemini: geminiSeenThrough = id
        }
    }

    /// Model provider can differ from the agent when Codex runs Claude through a proxy.
    var provider: Backend {
        if backend == .codex, codex?.model?.lowercased().hasPrefix("claude") == true { return .claude }
        return backend
    }

    /// The folder this chat is tied to: its project's, its dedicated thread folder, its Studio's, its Hub's, or its standalone Chat folder.
    var boundFolder: String? { sidechatFolder ?? projectFolder ?? studioWorkingFolder ?? studioFolder ?? hubFolder ?? chatFolder }

    /// The dedicated subfolder owned by a Studio or Hub thread (e.g. `playcase-arcade/banner-fall`
    /// or `PlayCase/meta-ads-christmas-2026`), each with its own `CONTEXT.md`.
    var threadFolder: String? {
        guard (studioID != nil || hubID != nil), let work = studioWorkingFolder, !work.isEmpty else { return nil }
        if work == studioFolder || work == hubFolder { return nil }
        let normWork = RuntimePaths.normalize(work)
        if let sf = studioFolder, RuntimePaths.normalize(sf) == normWork { return nil }
        if let hf = hubFolder, RuntimePaths.normalize(hf) == normWork { return nil }
        return work
    }

    var threadFolderName: String? {
        threadFolder.map { URL(fileURLWithPath: $0).lastPathComponent }
    }

    var threadContextFile: String? {
        threadFolder.map { Studio.threadContextFile(for: $0) }
    }

    /// Whether the chat's place is a project: its session, a worktree of it (which has a project
    /// folder of its own), or a Sidechat (a work thread) in it. Not a Studio's or Hub-root's chats,
    /// nor a project converted into a Studio. Only project places act as orchestrators
    /// (plans/work-threads.md).
    var isInProject: Bool { studioID == nil && hubID == nil && (projectFolder != nil || sidechatProjectFolder != nil) }
    /// True for regular Sidechats (sharing the parent's folder without a worktree; excludes sidequests and work threads).
    var isReadOnlySidechat: Bool { sidechatOf != nil && sidequestOf == nil && workOf == nil }
    /// True for the permanent top-level Chatterbox project thread (cannot be archived or deleted).
    var isMainChatterboxThread: Bool {
        guard worktreeOf == nil, sidechatOf == nil, sidequestOf == nil, workOf == nil, agentID == nil, automationID == nil else {
            return false
        }
        if let nick = projectNickname, nick.caseInsensitiveCompare("Chatterbox") == .orderedSame { return true }
        if let folder = projectFolder {
            let name = URL(fileURLWithPath: folder).lastPathComponent
            if name.caseInsensitiveCompare("Chatterbox") == .orderedSame { return true }
        }
        return false
    }

    /// Where the chat sits in the sidebar, as AppModel's session index groups it.
    struct Place: Equatable {
        var archived: Bool
        var sidechatOf: UUID?
        var sidequestOf: UUID?
        var worktreeOf: String?
        var projectFolder: String?
        var convertedProjectFolder: String?
        var studioID: UUID?
        var studioWorkingFolder: String?
        var hubID: UUID?
        var agentID: UUID?
        var automationID: UUID?
        var chatCategoryID: UUID?
    }
    var place: Place {
        Place(archived: archivedAt != nil, sidechatOf: sidechatOf, sidequestOf: sidequestOf, worktreeOf: worktreeOf,
              projectFolder: projectFolder, convertedProjectFolder: convertedProjectFolder, studioID: studioID,
              studioWorkingFolder: studioWorkingFolder, hubID: hubID, agentID: agentID, automationID: automationID,
              chatCategoryID: chatCategoryID)
    }

    /// The agent processes this chat has in the background host, so a relaunch can pick up
    /// a reply that kept going while the app was closed. Older records leave these unset.
    var claudeHost: HostLink?
    var codexHost: HostLink?
    var geminiHost: HostLink?
    /// Subagents and background commands still running (see BackgroundTasks.swift).
    var backgroundTasks: [BackgroundTask]?

    /// Keeps the persisted JSON key `"assistantID"` for backward compatibility with existing
    /// saved `Conversations/*.json` files while using `agentID` throughout Swift code.
    enum CodingKeys: String, CodingKey {
        case id, title, createdAt, archivedAt, updatedAt, model, effort, claudeFastMode, personality
        case sentPersonality, instructionsVersion, sentUserInstructions, sentSecretsKey
        case useComputer, sentComputerNote, runOn, remoteFolder, openModel, bedrockModel
        case sentStudioInstructions, sentTagsKey, sentHubKey, brief, sentBrief, claudeForkPending, forkedFrom
        case remoteControl, claudeTasks, items, claudeSessionID, codex, gemini, activeBackend
        case projectFolder, worktreeOf, worktreeBranch, sidechatOf, parentContext
        case sidequestOf, sidequestTask, sidequestReturned, pcErrand, automationID
        case agentID = "assistantID"
        case workOf, workReported, workReportedAt, workTurnEndedAt, workPendingSince
        case pressureHold, pendingAutomaticMessages, autoResumeQueued, autoResumePausedReason
        case sidechatFolder, sidechatProjectFolder, convertedProjectFolder
        case studioID, studioFolder, studioWorkingFolder, hubID, hubFolder, chatFolder, chatCategoryID
        case mainSince, mainPending, statusSeen, freshStart, continuedIn
        case githubRepo, gitRemote, currentIssue
        case projectNickname, tags, claudeCanEdit, claudeMode
        case claudeSeenThrough, codexSeenThrough, geminiSeenThrough, pendingHandoff
        case turnStartedAt, turnDates, turnCompletions, savedContext
        case pendingShellContext, pendingDraftEdits
        case claudeHost, codexHost, geminiHost, backgroundTasks
    }

    /// Navigation has no reason to retain agent instructions, replay state or messages.
    func navigationMetadata() -> ConversationRecord {
        var copy = self
        copy.items = []
        copy.claudeHost = nil; copy.codexHost = nil; copy.geminiHost = nil
        copy.pendingHandoff = nil; copy.pendingShellContext = nil; copy.pendingDraftEdits = nil
        copy.parentContext = nil
        copy.sentPersonality = nil; copy.instructionsVersion = nil
        copy.sentUserInstructions = nil; copy.sentSecretsKey = nil
        copy.sentStudioInstructions = nil; copy.sentTagsKey = nil; copy.sentHubKey = nil; copy.sentBrief = nil; copy.brief = nil
        copy.sentComputerNote = nil
        copy.claudeTasks = nil; copy.sidequestTask = nil
        return copy
    }

    /// Everything the service needs at startup and for routing, lists, Desk, and host
    /// reattachment, without the transcript `items` or large handoff strings. Never written
    /// back to `Conversations/<id>.json`.
    func indexMetadata() -> ConversationRecord {
        var copy = self
        copy.items = []
        copy.pendingHandoff = nil
        copy.pendingShellContext = nil
        copy.pendingDraftEdits = nil
        copy.parentContext = nil
        copy.sentUserInstructions = nil
        copy.sentStudioInstructions = nil
        copy.sentTagsKey = nil
        copy.sentHubKey = nil
        return copy
    }
}

/// An in-place edit the user made to a ```draft / ```email card in an assistant message,
/// waiting to be sent to the agent on the next turn so actions use the edited text.
struct PendingDraftEdit: Codable, Equatable {
    var itemID: UUID
    var draftIndex: Int
    var text: String
}

/// What a work thread waits on while the Mac is under pressure (ChatSession+Pressure): its first
/// turn waits for OK; a later turn, held while the Mac was overloaded, for Busy or better.
struct PressureHold: Codable, Equatable {
    struct Message: Codable, Equatable {
        var text: String
        /// Marked as Chatterbox's own once sent (a sidequest's answer, say), with its label.
        var automatic: Bool? = nil
        var detail: String? = nil
        var sidequest: UUID? = nil
    }
    var since: Date
    /// "ok" or "busy": the level it waits for, at most.
    var until: String
    /// The level that held it, for showing ("busy" or "overloaded").
    var level: String
    var messages: [Message]
    /// A new work thread's first turn (rather than a later one).
    var first: Bool? = nil
}

struct ParentContext: Codable, Equatable {
    var sourceID: UUID
    var sourceTitle: String
    var sourceBackend: Backend
    var capturedAt: Date
    var text: String
}

/// Where a chat's agent runs in ChatterboxHost and how far its output had been handled when
/// the chat was last saved. The turn bookkeeping is saved with it, so replaying from `offset`
/// continues exactly where the saved transcript stops: no repeated or half-built rows.
struct HostLink: Codable, Equatable {
    var processID: String
    var offset: Int
    /// A turn was in progress.
    var running: Bool
    var claude: ClaudeTurnState?
    var codex: CodexTurnState?
    var gemini: GeminiTurnState?
}

/// The Gemini side's per-turn bookkeeping (see ChatSession+Gemini).
struct GeminiTurnState: Codable, Equatable {
    var sessionReady: Bool
    var textItem: UUID?
    var thoughtItem: UUID?
    var textItems: [UUID]
    var toolItems: [String: UUID]
    var planItem: UUID?
    var stopRequested: Bool
    /// Queued user rows waiting for this turn to finish (restored across service restarts).
    var queuedItemIDs: [UUID]? = nil
    /// JSON-RPC id of the active `session/prompt` request, so any reply or error closes the turn.
    var promptRequestID: String? = nil
}

/// The Claude side's per-turn bookkeeping (see ChatSession+Claude).
struct ClaudeTurnState: Codable, Equatable {
    struct ToolCall: Codable, Equatable {
        var name: String
        var input: JSON
    }
    var render: ResponseRender
    var toolItems: [String: UUID]
    var toolCalls: [String: ToolCall]
    var planItem: UUID?
    var streamedMessages: [String]
    var stopRequested: Bool
}

/// The Codex side's per-turn bookkeeping (see ChatSession+Codex).
struct CodexTurnState: Codable, Equatable {
    var turnID: String?
    var items: [String: UUID]
    var planItems: [String: UUID]
    var turnMessageItems: [UUID]
    var stopRequested: Bool
    /// Queued user rows waiting for steering or the next turn (restored across service restarts).
    var queuedItemIDs: [UUID]? = nil
}
