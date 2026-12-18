import Foundation
import CryptoKit
import ImageIO
import UniformTypeIdentifiers

// The Desk: tasks (desk.json), place proposals, and what needs Shelby. plans/front-desk.md
// The board's Review and Done: plans/desk-board.md
// Tasks linked to threads, and work threads: plans/work-threads.md

/// The Desk: what needs Shelby, work waiting to be placed, and what's working. It never does
/// work itself: starting a request opens a session in its Studio or project (or continues one
/// already there doing the same work), so work stays in its compartment. The service owns it; the phone and Claude's connector reach it through
/// the companion API (/v1/desk), the Mac app through the service socket (operation "desk").
///
/// A request is a **task**: it stays on the Desk once started, linked to the thread doing it
/// (one task per thread, one thread per task), and moves across the board with that thread:
/// To do (not linked), Working, Needs you, Review, Done (its thread archived,
/// for a week). Threads with no task show only when they need Shelby.
///
/// Only the tasks and what was silenced are kept (desk.json in the data folder). What needs
/// Shelby, what's working and what's ready come from the sessions each time they're asked for.
@MainActor
final class DeskStore {
    static let shared = DeskStore()
    typealias Failure = CompanionServer.Failure

    /// Every task, newest first: To do, linked to a thread, or done this week.
    private(set) var tasks: [TaskRecord] = []
    /// Scoped Desk Agents: each owns a Studio, project, or General slice.
    private(set) var agents: [Companion.DeskAgent] = []
    /// Tracks how many Desk card changes occurred during an Agent's active run(s), for quiet no-op reporting.
    private var agentRunChanges: [UUID: Int] = [:]
    /// Tracks how many messages an Agent delegated to project threads via `tell` during its active run.
    private var agentRunDelegations: [UUID: Int] = [:]
    /// To do: tasks waiting to be placed and started (or linked), newest first.
    var requests: [Companion.DeskRequest] { tasks.filter(isToDo).map { request(for: $0) } }
    /// Waiting things Shelby silenced: off the Desk, still waiting in their sessions. Each goes
    /// once it no longer waits.
    private(set) var silences: [Silence] = []
    /// Sessions Shelby put on the Desk without a task: their questions, permissions and plans
    /// show in Needs you. Otherwise only sessions carrying a task (and their sidequests) do.
    private(set) var followed: Set<UUID> = []
    /// Goes up whenever anything the Desk shows changes, including what sessions are doing.
    private(set) var revision = 1
    /// After the Desk changed, with what it shows now: the service tells the app (desk.changed).
    var onChange: ((Companion.Desk) -> Void)?
    /// Sends a started request to its session: a new one's first message, or the next in one
    /// continued (queued while it works, as the phone's send is). Tests replace it, so no agent starts.
    var sendFirstMessage: (ChatSession, String) -> Void = { session, text in session.send(text) }

    /// The most tasks kept to do; the oldest go first.
    static let limit = 200
    /// The most silences kept; the oldest go first.
    static let silenceLimit = 500
    /// The most sessions offered to continue, and the least a match scores to be offered.
    static let threadLimit = 5
    static let threadMinimum = 2
    /// How long a reply that ends on a question counts as waiting on Shelby.
    static let replyWindow: TimeInterval = 48 * 3600
    /// How long a completed task stays in Done (and in desk.json).
    static let doneWindow: TimeInterval = 7 * 86_400
    /// Keep the newest results plus any older drafts still awaiting review.
    static let readyLimit = 50
    static let loose = Companion.DeskPlace(kind: "loose", id: nil, name: "Loose session",
                                           detail: "A session of its own, in no Studio or project.")

    /// One waiting thing silenced. An approval, plan or questions is its own item; a reply is
    /// the reply itself and the question it ends on, so a newer reply that asks shows again.
    /// A session Review ("ready") is its last reply: anything newer shows it again.
    struct Silence: Codable, Hashable {
        var chatID: UUID
        /// The approval's, plan's or questions' item, or the reply's.
        var itemID: UUID
        /// A DeskWaiting's kind, or "ready".
        var kind: String
        /// What it asked, as the Desk said it.
        var text: String
        var silencedAt: Date
    }

    /// A task: a request, and the thread doing it once it's linked.
    /// Bound to the linked thread's latest user message. Never carry an old
    /// handoff forward to a request for revisions, even across a restart.
    struct DraftReview: Codable, Hashable {
        var ready: Bool
        var userID: UUID?
        var subject: String?
        var changedAt: Date
        var manual: Bool = false
    }

    struct TaskRecord: Codable, Hashable {
        var id: UUID
        var text: String
        var source: String
        var createdAt: Date
        var proposed: Companion.DeskPlace?
        var note: String? = nil
        /// Combined goal for this task (what done looks like together).
        var goal: String? = nil
        /// The thread doing it; nil while it's to do.
        var chatID: UUID? = nil {
            didSet { if oldValue != chatID { draftReview = nil; sentDraftTurn = nil } }
        }
        var draftReview: DraftReview? = nil
        /// Resume must not rediscover the sent draft from its old transcript.
        var sentDraftTurn: UUID? = nil

        mutating func markDraftSent(turn: UUID? = nil) {
            guard let review = draftReview, isOpen, let chatID, heldAt == nil else { return }
            sentDraftTurn = turn ?? review.userID ?? chatID
            draftReview = nil
            heldAt = DeskStore.wholeSeconds()
            heldReason = "response"
        }
        var linkedAt: Date? = nil
        /// Host computer where `chatID` runs when linked to a peer Mac (e.g. "MacBook").
        var chatHost: String? = nil
        /// When it was marked complete (its thread archived).
        var completedAt: Date? = nil
        /// Dismissed from Done by Shelby before the 7-day window expires (kept in `tasks` until
        /// `doneWindow` so source checks don't re-import it, and the archived session stays intact).
        var dismissedAt: Date? = nil
        /// Named after its thread (put on the Desk as the thread was made): the first message,
        /// then the thread's own name, renamed with it.
        var followsThread: Bool? = nil
        /// Where it came from: a ClickUp task or an email (plans/source-linked-tasks.md).
        var origin: Companion.DeskOrigin? = nil
        /// Can an agent prepare it for review without Shelby? (plans/desk-confidence.md)
        var confidence: Companion.DeskConfidence? = nil
        /// Started by itself because it scored Yes.
        var autoStarted: Bool? = nil
        /// Manual workflow pause; the thread and its progress stay linked.
        var heldAt: Date? = nil
        /// Why it's held: "response" (waiting for someone's reply), or nil for a plain hold.
        var heldReason: String? = nil
        /// Added by a Desk source check (the always-on Desk, Check for updates): it waits for
        /// Shelby to start it, whatever its score (Shelby, November 24: approve on the Desk).
        var suggested: Bool? = nil
        /// Desk Agent provenance.
        var agentID: UUID? = nil
        var lastUpdatedByAgentAt: Date? = nil
        var lastAgentNote: String? = nil
        /// Set by `desk suggest-done` when an upstream source says the task is complete; shows one-tap Mark Done.
        var suggestedDoneReason: String? = nil

        enum CodingKeys: String, CodingKey {
            case id, text, source, createdAt, proposed, note, goal, chatID, chatHost, linkedAt, completedAt, dismissedAt
            case followsThread, origin, confidence, autoStarted, heldAt, heldReason, suggested, suggestedDoneReason, draftReview, sentDraftTurn
            case agentID, lastUpdatedByAgentAt, lastAgentNote
            case assistantID, lastUpdatedByAssistantAt, lastAssistantNote
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decode(UUID.self, forKey: .id)
            text = try c.decode(String.self, forKey: .text)
            source = try c.decode(String.self, forKey: .source)
            createdAt = try c.decode(Date.self, forKey: .createdAt)
            proposed = try c.decodeIfPresent(Companion.DeskPlace.self, forKey: .proposed)
            note = try c.decodeIfPresent(String.self, forKey: .note)
            goal = try c.decodeIfPresent(String.self, forKey: .goal)
            chatID = try c.decodeIfPresent(UUID.self, forKey: .chatID)
            chatHost = try c.decodeIfPresent(String.self, forKey: .chatHost)
            linkedAt = try c.decodeIfPresent(Date.self, forKey: .linkedAt)
            draftReview = try c.decodeIfPresent(DraftReview.self, forKey: .draftReview)
            sentDraftTurn = try c.decodeIfPresent(UUID.self, forKey: .sentDraftTurn)
            completedAt = try c.decodeIfPresent(Date.self, forKey: .completedAt)
            dismissedAt = try c.decodeIfPresent(Date.self, forKey: .dismissedAt)
            followsThread = try c.decodeIfPresent(Bool.self, forKey: .followsThread)
            origin = try c.decodeIfPresent(Companion.DeskOrigin.self, forKey: .origin)
            confidence = try c.decodeIfPresent(Companion.DeskConfidence.self, forKey: .confidence)
            autoStarted = try c.decodeIfPresent(Bool.self, forKey: .autoStarted)
            heldAt = try c.decodeIfPresent(Date.self, forKey: .heldAt)
            heldReason = try c.decodeIfPresent(String.self, forKey: .heldReason)
            suggested = try c.decodeIfPresent(Bool.self, forKey: .suggested)
            agentID = try c.decodeIfPresent(UUID.self, forKey: .agentID) ?? c.decodeIfPresent(UUID.self, forKey: .assistantID)
            lastUpdatedByAgentAt = try c.decodeIfPresent(Date.self, forKey: .lastUpdatedByAgentAt) ?? c.decodeIfPresent(Date.self, forKey: .lastUpdatedByAssistantAt)
            lastAgentNote = try c.decodeIfPresent(String.self, forKey: .lastAgentNote) ?? c.decodeIfPresent(String.self, forKey: .lastAssistantNote)
            suggestedDoneReason = try c.decodeIfPresent(String.self, forKey: .suggestedDoneReason)
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(id, forKey: .id)
            try c.encode(text, forKey: .text)
            try c.encode(source, forKey: .source)
            try c.encode(createdAt, forKey: .createdAt)
            try c.encodeIfPresent(proposed, forKey: .proposed)
            try c.encodeIfPresent(note, forKey: .note)
            try c.encodeIfPresent(goal, forKey: .goal)
            try c.encodeIfPresent(chatID, forKey: .chatID)
            try c.encodeIfPresent(chatHost, forKey: .chatHost)
            try c.encodeIfPresent(linkedAt, forKey: .linkedAt)
            try c.encodeIfPresent(draftReview, forKey: .draftReview)
            try c.encodeIfPresent(sentDraftTurn, forKey: .sentDraftTurn)
            try c.encodeIfPresent(completedAt, forKey: .completedAt)
            try c.encodeIfPresent(dismissedAt, forKey: .dismissedAt)
            try c.encodeIfPresent(followsThread, forKey: .followsThread)
            try c.encodeIfPresent(origin, forKey: .origin)
            try c.encodeIfPresent(confidence, forKey: .confidence)
            try c.encodeIfPresent(autoStarted, forKey: .autoStarted)
            try c.encodeIfPresent(heldAt, forKey: .heldAt)
            try c.encodeIfPresent(heldReason, forKey: .heldReason)
            try c.encodeIfPresent(suggested, forKey: .suggested)
            try c.encodeIfPresent(agentID, forKey: .agentID)
            try c.encodeIfPresent(lastUpdatedByAgentAt, forKey: .lastUpdatedByAgentAt)
            try c.encodeIfPresent(lastAgentNote, forKey: .lastAgentNote)
            try c.encodeIfPresent(suggestedDoneReason, forKey: .suggestedDoneReason)
        }

        init(_ request: Companion.DeskRequest) {
            id = request.id; text = request.text; source = request.source; createdAt = request.createdAt
            proposed = request.proposed; note = request.note; goal = request.goal; origin = request.origin; confidence = request.confidence
            suggested = request.suggested; agentID = request.agentID
            lastUpdatedByAgentAt = request.lastUpdatedByAgentAt; lastAgentNote = request.lastAgentNote
            suggestedDoneReason = request.suggestedDoneReason
        }
        var request: Companion.DeskRequest { request(agentName: nil) }
        func request(agentName: String?) -> Companion.DeskRequest {
            .init(id: id, text: text, source: source, createdAt: createdAt, proposed: proposed, note: note, goal: goal,
                  origin: origin, check: DeskOriginRules.check(origin, column: .todo, since: createdAt), confidence: confidence,
                  suggested: suggested, agentID: agentID, agentName: agentName,
                  lastUpdatedByAgentAt: lastUpdatedByAgentAt, lastAgentNote: lastAgentNote,
                  suggestedDoneReason: suggestedDoneReason)
        }
        var isOpen: Bool { completedAt == nil }
    }

    private struct Saved: Codable {
        var revision: Int
        /// To do, as builds from before tasks read it.
        var requests: [Companion.DeskRequest]
        /// Nil in a desk.json from before silencing.
        var silences: [Silence]? = nil
        /// Every task; nil in a desk.json from before tasks, whose requests become tasks to do.
        var tasks: [TaskRecord]? = nil
        var sourceChecks: [String: Companion.DeskIngestResult]? = nil
        /// Nil in a desk.json from before following.
        var followed: [UUID]? = nil
        /// Scoped Desk Agents; nil in older desk.json files (also reads legacy "assistants").
        var agents: [Companion.DeskAgent]? = nil

        enum CodingKeys: String, CodingKey {
            case revision, requests, silences, tasks, sourceChecks, followed, agents, assistants
        }

        init(
            revision: Int, requests: [Companion.DeskRequest], silences: [Silence]? = nil,
            tasks: [TaskRecord]? = nil, sourceChecks: [String: Companion.DeskIngestResult]? = nil,
            followed: [UUID]? = nil, agents: [Companion.DeskAgent]? = nil
        ) {
            self.revision = revision; self.requests = requests; self.silences = silences
            self.tasks = tasks; self.sourceChecks = sourceChecks; self.followed = followed
            self.agents = agents
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            revision = try c.decode(Int.self, forKey: .revision)
            requests = try c.decode([Companion.DeskRequest].self, forKey: .requests)
            silences = try c.decodeIfPresent([Silence].self, forKey: .silences)
            tasks = try c.decodeIfPresent([TaskRecord].self, forKey: .tasks)
            sourceChecks = try c.decodeIfPresent([String: Companion.DeskIngestResult].self, forKey: .sourceChecks)
            followed = try c.decodeIfPresent([UUID].self, forKey: .followed)
            agents = try c.decodeIfPresent([Companion.DeskAgent].self, forKey: .agents)
                ?? c.decodeIfPresent([Companion.DeskAgent].self, forKey: .assistants)
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(revision, forKey: .revision)
            try c.encode(requests, forKey: .requests)
            try c.encodeIfPresent(silences, forKey: .silences)
            try c.encodeIfPresent(tasks, forKey: .tasks)
            try c.encodeIfPresent(sourceChecks, forKey: .sourceChecks)
            try c.encodeIfPresent(followed, forKey: .followed)
            try c.encodeIfPresent(agents, forKey: .agents)
        }
    }
    private struct Content: Equatable {
        var needsYou: [Companion.DeskWaiting]
        var incoming: [Companion.DeskRequest]
        var working: [Companion.DeskWorking]
        var silenced: [Companion.DeskWaiting]
        var ready: [Companion.DeskReady] = []
        var done: [Companion.DeskDone] = []
        var linked: [Companion.DeskTask] = []
        var sourcePull: Companion.DeskSourcePull? = nil
        var onHold: [Companion.DeskHeld] = []
        var followed: [UUID] = []
        var agents: [Companion.DeskAgent] = []
    }
    /// Something a session waits on Shelby for.
    private struct Waiting {
        var date: Date
        var item: Companion.DeskWaiting
        /// What silences it: the request's own item, or the reply's.
        var itemID: UUID

        func silenced(by silence: Silence) -> Bool {
            silence.kind != "ready" && silence.chatID == item.chatID && silence.itemID == itemID && (item.kind != "reply" || silence.text == item.text)
        }
    }
    /// A session's finished reply, asking nothing.
    private struct Finished {
        var date: Date
        var item: Companion.DeskReady
        /// The reply: what silencing it hides.
        var replyID: UUID
    }

    private let file: URL
    private var sourceChecks: [String: Companion.DeskIngestResult] = [:]
    private var ingesting = false
    /// What the Desk last showed, to notice changes.
    private var shown: Content?
    private var refreshScheduled = false
    private var saveScheduled = false
    /// Where sessions live; the companion server's, wherever it runs (the service, or the app
    /// running its own conversations).
    private var model: AppModel? { CompanionServer.shared.model }

    init(file: URL = RuntimePaths.data.appendingPathComponent("desk.json")) {
        self.file = file
        DeskMemory.hubFolderResolver = { [weak self] agentID in
            self?.hubFolder(forAgent: agentID)
        }
        guard let data = try? Data(contentsOf: file) else { return }
        if let saved = try? Companion.decoder.decode(Saved.self, from: data) {
            // Requests from before tasks are tasks to do; sessions aren't made tasks.
            tasks = (saved.tasks ?? saved.requests.map(TaskRecord.init)).sorted { $0.createdAt > $1.createdAt }
            // Tasks from before sources: a ClickUp link in the note or text is their source.
            for index in tasks.indices where tasks[index].origin == nil {
                tasks[index].origin = DeskOriginRules.clickUp(in: (tasks[index].note ?? "") + "\n" + tasks[index].text)
            }
            silences = saved.silences ?? []
            followed = Set(saved.followed ?? [])
            sourceChecks = saved.sourceChecks ?? [:]
            agents = saved.agents ?? []
            // Upgrade the original USA Archery preset in place. Keep its ID,
            // enabled state, weekday selection and explicit sender exclusions.
            for i in agents.indices where agents[i].name == "Archie" && agents[i].scopeLabel == "USA Archery" {
                guard var watchers = agents[i].watchers else { continue }
                for j in watchers.indices {
                    let w = watchers[j]
                    if w.kind == "agentBrowserEmail", w.includeSent == nil, w.enabled,
                       w.intervalMinutes == 5, w.activeStartHour == 8, w.activeEndHour == 20,
                       AgentBrowserEmailScraper.sentURL(w.url) != nil {
                        watchers[j].useOutlookSweep()
                    }
                }
                agents[i].watchers = watchers
            }
            for agent in agents {
                if let hubDir = hubFolder(forAgent: agent.id) {
                    DeskMemory.migrateToHubIfNeeded(agentID: agent.id, hubFolder: hubDir)
                }
                DeskMemory.forAgent(agent.id).ensure(agentName: agent.name, scopeLabel: agent.scopeLabel)
            }
            // Sessions may have changed while the service was down.
            revision = saved.revision + 1
        } else {
            // Kept aside rather than overwritten by the next save.
            let aside = file.deletingPathExtension().appendingPathExtension("unreadable.json")
            try? FileManager.default.removeItem(at: aside)
            try? FileManager.default.moveItem(at: file, to: aside)
            RuntimeHooks.note("The Desk's saved requests couldn't be read; kept as \(aside.lastPathComponent).")
        }
    }

    // MARK: - What it shows

    /// The Desk now. A change since it was last shown gets a new revision (and is announced).
    func snapshot() -> Companion.Desk {
        let content = current()
        if let shown, shown != content {
            revision += 1
            self.shown = content
            let desk = Self.desk(content, revision: revision)
            scheduleSave()
            onChange?(desk)
            return desk
        }
        shown = content
        return Self.desk(content, revision: revision)
    }

    /// Sessions changed (a reply started or ended, a question came or was answered, one was
    /// renamed or archived): looks once a burst settles, and announces the Desk if that changed it.
    func sessionsChanged() {
        guard !refreshScheduled else { return }
        refreshScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.refreshScheduled = false
                _ = self.snapshot()
                // A thread finished: an auto-started slot may be free.
                self.autoStartWaiting()
            }
        }
    }

    /// Where work can go: every open Studio and project, then a loose session.
    func places() -> [Companion.DeskPlace] {
        choices().map(Self.place) + [Self.loose]
    }

    /// Sessions already in `place` (else where the request was proposed) that look like the
    /// same work, best first: the request's and its note's words in each one's title (counted
    /// twice) and in what it was first asked and last said. Only that Studio's or project's
    /// own, open sessions; sidequests and automation runs report to their session instead.
    /// The best is a clear match when it scores well and well ahead of the next. With `all`
    /// (Link a thread), every one there, the rest ("other") after the matches, newest first.
    /// Each names the open task it already carries.
    func threads(for id: UUID, place chosen: Companion.DeskPlace? = nil, all: Bool = false) throws -> [Companion.DeskThread] {
        guard let request = requests.first(where: { $0.id == id }) else { throw Failure(status: 404, message: "That request is gone.") }
        guard let place = chosen ?? request.proposed else { return [] }
        let said = PlaceSuggestion.words(request.text + (request.note.map { "\n" + $0 } ?? ""))
        guard all || !said.isEmpty else { return [] }
        let scored = sessions(in: place)
            .map { ($0, said.isEmpty ? 0 : Self.overlap(said, with: $0)) }
            .sorted { $0.1 != $1.1 ? $0.1 > $1.1 : Self.lastActive($0.0) > Self.lastActive($1.0) }
        let matching = scored.filter { $0.1 >= Self.threadMinimum }.prefix(all ? Int.max : Self.threadLimit)
        let ranked = all ? scored : Array(matching)
        let scores = matching.map(\.1)
        let clear = (scores.first ?? 0) >= 4 && (scores.count < 2 || scores[0] >= scores[1] + 3)
        return ranked.enumerated().map { index, entry in
            let session = entry.0
            // A thread carrying another open task is never the clear choice: continuing it sends
            // that task back to To do, so it's only ever picked on purpose (Shelby, 2026-11-07).
            let carries = openTask(for: session.id).map { $0.id != id } ?? false
            let match = entry.1 < Self.threadMinimum ? "other" : index == 0 && clear && !carries ? "clear" : "possible"
            return .init(id: session.id, title: session.title, detail: session.lastActionSummary.map { Self.short($0, limit: 160) },
                         settings: session.settingsDescription, updatedAt: Self.lastActive(session), isRunning: session.isRunning,
                         match: match, task: openTask(for: session.id).map { Self.short($0.text, limit: 160) })
        }
    }

    /// What a new session in `place` would start with, given the picks so far (New Chat's
    /// options for a Studio, a project's Sidechat, or a loose session). Nothing is created.
    /// With `chat`, what that session would run on with the picks instead (Continue).
    func options(for place: Companion.DeskPlace, picks: Companion.SettingsRequest = .init(), chat: UUID? = nil) throws -> Companion.ChatOptions {
        guard let model else { throw Failure(status: 503, message: "Chatterbox is starting.") }
        if let chat {
            guard let session = model.sessions.first(where: { $0.id == chat && $0.record.archivedAt == nil }) else {
                throw Failure(status: 404, message: "That session is gone.")
            }
            return CompanionMapper.options(CompanionMapper.draftChat(picks, like: session))
        }
        switch place.kind {
        case "studio":
            guard let studio = place.id.flatMap(model.studio), studio.archivedAt == nil else { throw Failure(status: 404, message: "That Studio is gone.") }
            return CompanionMapper.options(CompanionMapper.draftChat(picks, studio: studio))
        case "project":
            guard let project = model.sessions.first(where: { $0.id == place.id && $0.record.archivedAt == nil && $0.record.projectFolder != nil }) else {
                throw Failure(status: 404, message: "That project's session is gone.")
            }
            return CompanionMapper.options(CompanionMapper.draftChat(picks, studio: nil, project: project))
        default:
            return CompanionMapper.options(CompanionMapper.draftChat(picks, studio: nil))
        }
    }

    // MARK: - Changing it

    /// Puts a request on the Desk, proposing the place it names, or else the one place that
    /// clearly fits from each Studio's instructions and project's brief (none when unsure).
    @discardableResult
    func add(_ body: Companion.DeskAddRequest, source fallback: String = "you") throws -> Companion.DeskRequest {
        let text = body.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw Failure(status: 400, message: "Say what needs doing.") }
        guard text.count <= 100_000 else { throw Failure(status: 400, message: "That's too long for the Desk.") }
        let note = Self.clean(body.note).map { String($0.prefix(4_000)) }
        let goal = Self.clean(body.goal).map { String($0.prefix(4_000)) }
        let source = Self.clean(body.source).map { String($0.lowercased().prefix(32)) } ?? fallback
        let deskAgent = body.agentID.flatMap { id in agents.first { $0.id == id } }
        let choices = choices()
        var proposed: Companion.DeskPlace?
        if body.placeKind?.lowercased() == "loose" {
            proposed = Self.loose
        } else if let pid = body.placeID,
                  let match = choices.first(where: { $0.id == pid && (body.placeKind == nil || $0.kind.rawValue == body.placeKind?.lowercased()) }) {
            proposed = Self.place(match)
        } else if let name = Self.clean(body.place) {
            if ["loose", "loose session", "none", "no place"].contains(name.lowercased()) {
                proposed = Self.loose
            } else if let match = PlaceSuggestion.named(name, among: choices) {
                proposed = Self.place(match)
            } else {
                throw Failure(status: 404, message: "No single Studio or project is called \(name).")
            }
        } else if let deskAgent, let scopedPlace = placeForAgent(deskAgent, among: choices) {
            proposed = scopedPlace
        } else {
            proposed = PlaceSuggestion.best(for: text + (note.map { "\n" + $0 } ?? ""), among: choices).map(Self.place)
        }
        if let deskAgent {
            try assertInScope(place: proposed, agent: deskAgent)
        }
        // Whole seconds, as desk.json keeps it.
        let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
        var origin: Companion.DeskOrigin?
        if let ref = Self.clean(body.origin) {
            guard let parsed = DeskOriginRules.parse(ref) else {
                throw Failure(status: 400, message: "A source is clickup:<task id or link> or email:<message id>.")
            }
            origin = parsed
        } else {
            origin = DeskOriginRules.clickUp(in: (note ?? "") + "\n" + text)
        }
        if let title = Self.clean(body.originTitle) { origin?.title = String(title.prefix(200)) }
        if let url = Self.clean(body.originURL) {
            guard origin != nil else { throw Failure(status: 400, message: "Give the source reference with its link.") }
            origin?.url = try DeskOriginRules.sourceURL(url)
        }
        var confidence: Companion.DeskConfidence?
        if let answer = Self.clean(body.confidence)?.lowercased() {
            guard ["yes", "no"].contains(answer) else { throw Failure(status: 400, message: "Confidence is yes or no.") }
            guard let reason = Self.clean(body.reason) else { throw Failure(status: 400, message: "Give the reason for the confidence: what makes it safe, or what needs Shelby.") }
            confidence = .init(canRunAlone: answer == "yes", reason: String(reason.prefix(300)), by: source, at: now)
        }
        // Compare the stored inventory, not the visible board (Review and Done are capped).
        // Re-importing work must not rescore it, restart it, or move its existing thread.
        if let origin, let existing = tasks.first(where: { $0.origin.map { DeskOriginRules.sameSource($0, origin) } ?? false }) {
            return existing.request
        }
        if let existing = tasks.first(where: { task in
            if task.origin != nil && origin != nil { return false }
            // Legacy imports without a source need exact content and context. Different
            // verified identities never collapse just because their titles happen to match.
            return Self.identityText(task.text) == Self.identityText(text)
                && Self.identityText(task.note ?? "") == Self.identityText(note ?? "")
                && task.proposed?.kind == proposed?.kind && task.proposed?.id == proposed?.id
        }) { return existing.request }
        let request = Companion.DeskRequest(
            id: UUID(), text: text, source: source, createdAt: now, proposed: proposed, note: note, goal: goal,
            origin: origin, confidence: confidence,
            // Cards added by an Agent always land in To do waiting for Shelby (never auto-started).
            suggested: deskAgent != nil ? true : nil,
            agentID: deskAgent?.id, agentName: deskAgent?.name,
            lastUpdatedByAgentAt: deskAgent != nil ? now : nil,
            lastAgentNote: deskAgent != nil ? (Self.clean(body.agentNote) ?? note) : nil
        )
        tasks.insert(TaskRecord(request), at: 0)
        if let deskAgent { agentRunChanges[deskAgent.id, default: 0] += 1 }
        // The oldest to do go first; linked and done ones stay.
        let todo = tasks.filter(isToDo)
        if todo.count > Self.limit { let old = Set(todo.suffix(todo.count - Self.limit).map(\.id)); tasks.removeAll { old.contains($0.id) } }
        changed()
        if !ingesting, deskAgent == nil {
            // A task added with a combined goal waits in To do for Shelby & an agent to work on
            // together rather than auto-starting an autonomous thread without her.
            if confidence == nil {
                if goal == nil { scoreQuickly(request.id) }
            } else {
                autoStartWaiting()
            }
        }
        return request
    }

    func sourceCheckResult(_ id: UUID) -> Companion.DeskIngestResult? { sourceChecks[id.uuidString] }
    /// A run thread starting its next check (one thread per automation): its last receipt goes.
    func clearSourceCheck(_ id: UUID) {
        guard sourceChecks.removeValue(forKey: id.uuidString) != nil else { return }
        try? persist()
    }

    /// Commit individual source findings and their receipt together. Existing identities use
    /// the same de-duplication rules as `desk add`; task threads and their columns stay put.
    func ingest(_ manifest: Companion.DeskIngestion, in session: ChatSession) throws -> Companion.DeskIngestResult {
        guard session.record.deskSourceCheck == true, session.record.automationID != nil, session.isRunning,
              session.record.archivedAt == nil, !ingesting else {
            throw Failure(status: 403, message: "Only an active Desk source check can ingest its findings.")
        }
        guard manifest.items.count <= Self.limit, manifest.updates.count <= 1_000, manifest.unavailable.count <= 100 else {
            throw Failure(status: 400, message: "Split this source check into a smaller manifest.")
        }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let fingerprint = SHA256.hash(data: try encoder.encode(manifest)).map { String(format: "%02x", $0) }.joined()
        let previous = sourceCheckResult(session.id)
        if let previous, previous.complete {
            guard previous.fingerprint == fingerprint else { throw Failure(status: 409, message: "This check already finished. Start a new check for more findings.") }
            return previous
        }
        let beforeTasks = tasks, beforeChecks = sourceChecks, beforeSilences = silences
        let beforeRevision = revision, beforeShown = shown
        ingesting = true
        defer { ingesting = false }
        do {
            var added = Set(previous?.added ?? []), updated = Set(previous?.updated ?? [])
            for var item in manifest.items {
                guard item.confidence != nil else { throw Failure(status: 400, message: "Give each request preparation confidence and its reason.") }
                item.source = session.record.backend.rawValue
                let ids = Set(tasks.map(\.id))
                let result = try add(item)
                if !ids.contains(result.id) {
                    guard session.record.deskSourceCheckIncludeNew != false else {
                        throw Failure(status: 409, message: "This check updates existing tasks only; it cannot add new ones.")
                    }
                    added.insert(result.id)
                    if let index = tasks.firstIndex(where: { $0.id == result.id }) { tasks[index].suggested = true }
                }
            }
            for update in manifest.updates {
                try reportOrigin(update)
                let origin = update.ref.flatMap(DeskOriginRules.parse)
                let matches = tasks.filter { task in
                    if let id = update.task { return task.id == id }
                    return origin.map { wanted in task.origin.map { DeskOriginRules.sameSource($0, wanted) } ?? false } ?? false
                }
                updated.formUnion(matches.map(\.id))
            }
            updated.subtract(added)
            let unavailable = Array(Set(manifest.unavailable.compactMap(Self.clean).map { String($0.prefix(300)) })).sorted()
            guard unavailable.count == Set(manifest.unavailable.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }).count else {
                throw Failure(status: 400, message: "Name each unavailable source clearly.")
            }
            let result = Companion.DeskIngestResult(finishedAt: Self.wholeSeconds(),
                added: added.sorted { $0.uuidString < $1.uuidString }, updated: updated.sorted { $0.uuidString < $1.uuidString },
                unavailable: unavailable, fingerprint: fingerprint)
            sourceChecks[session.id.uuidString] = result
            revision += 1
            let content = current()
            try persist()
            shown = content
            ingesting = false
            onChange?(Self.desk(content, revision: revision))
            // Only persisted findings can start preparation, under the normal confidence rules.
            autoStartWaiting()
            return result
        } catch {
            tasks = beforeTasks; sourceChecks = beforeChecks; silences = beforeSilences
            revision = beforeRevision; shown = beforeShown
            throw error
        }
    }

    // MARK: - Confidence and auto-start (plans/desk-confidence.md)

    /// Auto-started tasks working at once; the rest start as those finish.
    static let autoStartLimit = 2
    /// Settings → Background service: Yes tasks start by themselves (on by default). Tests set
    /// `autoStartOverride`.
    var autoStartOverride: Bool?
    var autoStartEnabled: Bool { autoStartOverride ?? (AppPreferences.defaults.object(forKey: "deskAutoStart") as? Bool ?? true) }
    /// Scores a task added without one (the quick pass); tests replace it, so no model runs.
    var scoreTask: (Companion.DeskRequest, Companion.DeskPlace?) async -> Companion.DeskConfidence? = { request, place in
        await DeskStore.quickScore(request, place: place)
    }
    /// Tasks auto-start tried (and failed to start), so they aren't tried again until restart.
    private var autoStartTried: Set<UUID> = []

    /// The quick pass: a small model scores a task nobody scored, against the rubric.
    private func scoreQuickly(_ id: UUID) {
        guard let request = requests.first(where: { $0.id == id }) else { return }
        let place = request.proposed.flatMap { proposed in places().first { $0.id == proposed.id && $0.kind == proposed.kind } } ?? request.proposed
        Task { [weak self] in
            guard let self, let score = await self.scoreTask(request, place) else { return }
            guard let index = self.tasks.firstIndex(where: { $0.id == id }), self.isToDo(self.tasks[index]), self.tasks[index].confidence == nil else { return }
            self.tasks[index].confidence = score
            self.changed()
            self.autoStartWaiting()
        }
    }

    /// Starts the To do tasks that scored Yes, oldest first, while fewer than two auto-started
    /// ones are working. Only with a reason and a proposed place, and not while its source
    /// disagrees with the board. New sessions still wait while the Mac is under pressure.
    func autoStartWaiting() {
        guard autoStartEnabled, let model else { return }
        let byID = Dictionary(model.sessions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let running = tasks.filter { task in
            guard task.autoStarted == true, task.isOpen, let chat = task.chatID, let session = byID[chat] else { return false }
            return session.isWorkingOn || session.isRunning || session.record.pressureHold != nil
        }.count
        var slots = Self.autoStartLimit - running
        guard slots > 0 else { return }
        let ready = tasks.filter { task in
            guard isToDo(task), task.suggested != true, !autoStartTried.contains(task.id), let score = task.confidence, score.canRunAlone,
                  !score.reason.trimmingCharacters(in: .whitespaces).isEmpty, task.proposed != nil else { return false }
            return DeskOriginRules.check(task.origin, column: .todo, since: task.createdAt) == nil
        }.sorted { $0.createdAt < $1.createdAt }
        for task in ready where slots > 0 {
            autoStartTried.insert(task.id)
            do { _ = try start(task.id, auto: true); slots -= 1 }
            catch { RuntimeHooks.note("The Desk couldn't start \u{201C}\(Self.short(task.text, limit: 60))\u{201D} by itself: \(error.localizedDescription)") }
        }
    }

    /// The rubric, as the quick pass is given it.
    static let rubric = """
    You score one task for Shelby's Desk: can an AI agent prepare a useful, reviewable deliverable without Shelby? Score the preparation, separately from approval to carry out an outbound action.
    Answer No if any of these blocks preparation:
    1. Creative judgment: it needs Shelby's taste or direction before meaningful work can proceed (choosing between designs or deciding a look).
    2. Missing info or access: something needed to prepare the deliverable isn't in the task, its note, its source or its place (a file, a detail, a login, a substantive decision).
    3. No preparatory work: the task is only sending, publishing, pushing live or changing an external system, with no useful deliverable that can be prepared for review.
    4. Approvals mid-preparation: an install, deletion, spending money or other permission is required before useful preparation can proceed.
    5. No clear place: it isn't clear which Studio or project it belongs in.
    Otherwise Yes: the work is clear, everything needed for preparation is at hand, and the agent can produce a reviewable result. Final approval to send, publish, follow up or change ClickUp is an outbound requirement; it is NOT a reason to score clear preparation No. A final review is not missing creative direction. High confidence never authorizes the outbound action.
    Examples: prepare a specified website policy correction from supplied copy, then request publication approval = Yes; draft a factual follow-up from a complete source thread, then request send approval = Yes; choose a new brand direction without Shelby's decision = No; prepare a correction without the replacement policy or required site access = No; only click Send on an existing message without authorization = No.
    The reason explains why preparation is possible for Yes, or what actually blocks preparation for No. When preparation is genuinely uncertain, answer No.
    Reply with JSON only: {"canRunAlone": true or false, "reason": "one short line about preparation; keep outbound approval separate"}
    """

    /// The quick pass itself: Claude Haiku with no tools or files, a minute at most. Nil when it
    /// doesn't answer (the task stays unscored and waits for Shelby, as before).
    static func quickScore(_ request: Companion.DeskRequest, place: Companion.DeskPlace?) async -> Companion.DeskConfidence? {
        var prompt = "Task: \(request.text)\nAdded by: \(request.source)"
        if let note = request.note { prompt += "\nNote: \(note)" }
        if let origin = request.origin { prompt += "\nSource: \(origin.kind) \(origin.title ?? origin.id)" }
        if let place {
            prompt += "\nPlace: \(place.kind) \u{201C}\(place.name)\u{201D}" + (place.detail.map { " — what belongs there: " + String($0.prefix(1_500)) } ?? "")
        } else {
            prompt += "\nPlace: none proposed"
        }
        guard let raw = await NextSteps.quick(prompt, system: rubric, backend: .claude) else { return nil }
        return parseScore(raw, at: wholeSeconds())
    }

    /// The quick pass's JSON answer.
    static func parseScore(_ raw: String, at: Date) -> Companion.DeskConfidence? {
        guard let open = raw.firstIndex(of: "{"), let close = raw.lastIndex(of: "}"), open < close,
              let object = try? JSONSerialization.jsonObject(with: Data(raw[open...close].utf8)) as? [String: Any],
              let yes = object["canRunAlone"] as? Bool,
              let reason = (object["reason"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !reason.isEmpty else { return nil }
        return .init(canRunAlone: yes, reason: String(reason.prefix(300)), by: "quick pass", at: at)
    }

    /// Silence: takes one waiting thing off the Desk, on every device, without answering it
    /// (an approval stays pending in its session). `id` is the DeskWaiting's: any of a
    /// session's approvals, plans or questions, or its id for the reply it waits on, whose
    /// `text` (when given) must still be what that reply asks. Something no longer waiting, or a
    /// reply since replaced, is left alone: the Desk shows what waits now. A session Ready to
    /// mark complete (its id, and the DeskReady's text) is hidden until something new happens
    /// in it. True when it's silenced.
    @discardableResult
    func silence(_ body: Companion.DeskSilenceRequest) -> Bool {
        let now = Date()
        // Whole seconds, as desk.json keeps it.
        let at = Date(timeIntervalSince1970: now.timeIntervalSince1970.rounded(.down))
        let silence: Silence
        if let session = model?.sessions.first(where: { $0.id == body.chatID }), session.record.archivedAt == nil {
            let all = waiting(in: session, now: now)
            if let found = all.first(where: { candidate in
                candidate.item.id == body.id && (candidate.item.kind != "reply" || body.text == nil || body.text == candidate.item.text)
            }) {
                guard !silences.contains(where: found.silenced) else { return true }
                silence = Silence(chatID: session.id, itemID: found.itemID, kind: found.item.kind, text: found.item.text, silencedAt: at)
            } else if all.isEmpty, body.id == session.id, !session.isRunning, let task = openTask(for: session.id),
                      case let finished = finished(session, task: task), body.text == nil || body.text == finished.item.text {
                guard !silences.contains(where: { $0.kind == "ready" && $0.chatID == session.id && $0.itemID == finished.replyID }) else { return true }
                silence = Silence(chatID: session.id, itemID: finished.replyID, kind: "ready", text: finished.item.text, silencedAt: at)
            } else {
                return false
            }
        } else if body.id == body.chatID,
                  let task = openTask(for: body.chatID),
                  let host = task.chatHost,
                  task.heldAt == nil {
            let readyText = task.lastAgentNote ?? task.note ?? "Tracked from \(host)"
            guard body.text == nil || body.text == readyText else { return false }
            guard !silences.contains(where: { $0.kind == "ready" && $0.chatID == body.chatID && $0.itemID == body.chatID && $0.text == readyText }) else { return true }
            silence = Silence(chatID: body.chatID, itemID: body.chatID, kind: "ready", text: readyText, silencedAt: at)
        } else {
            return false
        }
        silences.append(silence)
        if silences.count > Self.silenceLimit { silences.removeFirst(silences.count - Self.silenceLimit) }
        changed()
        return true
    }

    /// Unsilence: puts something silenced back on the Desk, on every device (Undo after
    /// silencing, and the "silenced" list). The body names it as `silence` did: an approval's,
    /// plan's or questions' item, or the session's id for a reply (with what it asks) or for a
    /// session Review. True when a silence went.
    @discardableResult
    func unsilence(_ body: Companion.DeskSilenceRequest) -> Bool {
        let before = silences.count
        silences.removeAll { silence in
            silence.chatID == body.chatID
                && (silence.itemID == body.id || (body.id == body.chatID && (body.text == nil || silence.text == body.text)))
        }
        guard silences.count < before else { return false }
        changed()
        return true
    }

    /// Mark complete: archives the session (its agent stops; nothing is removed), and the task
    /// it carries goes to Done for a week. Refused while it's working, so a reply is never cut off.
    /// Remote peer-hosted linked tasks (e.g. a MacBook thread tracked on Studio's Desk) complete
    /// their Desk task directly without requiring a local session copy.
    func complete(_ chatID: UUID) throws {
        if let model, let session = model.sessions.first(where: { $0.id == chatID }) {
            guard !session.isRunning else { throw Failure(status: 409, message: "That session is working. Mark it complete once it finishes.") }
            if session.record.archivedAt == nil {
                // As the phone's Archive: the Mac keeps showing what it was.
                let shown = model.selectedID
                model.archive(session)
                if let shown, shown != session.id, model.sessions.contains(where: { $0.id == shown }) { model.selectedID = shown }
            }
            let now = Self.wholeSeconds()
            for index in tasks.indices where tasks[index].chatID == chatID && tasks[index].completedAt == nil {
                tasks[index].completedAt = now
                tasks[index].dismissedAt = nil
                tasks[index].heldAt = nil
                tasks[index].heldReason = nil
                tasks[index].suggestedDoneReason = nil
            }
            changed()
            return
        }
        let remoteIndices = tasks.indices.filter { tasks[$0].chatID == chatID && tasks[$0].chatHost != nil }
        guard !remoteIndices.isEmpty else { throw Failure(status: 404, message: "That session is gone.") }
        let now = Self.wholeSeconds()
        var updated = false
        for index in remoteIndices where tasks[index].completedAt == nil {
            tasks[index].completedAt = now
            tasks[index].dismissedAt = nil
            tasks[index].heldAt = nil
            tasks[index].heldReason = nil
            tasks[index].suggestedDoneReason = nil
            updated = true
        }
        if updated { changed() }
    }

    /// Reopen: unarchives the session, and its task leaves Done (to wherever its thread is now).
    func reopen(_ chatID: UUID) throws {
        if model?.sessions.contains(where: { $0.id == chatID }) != true {
            // A task marked done without a thread (its id stands in for the session's): back to To do.
            if let index = tasks.firstIndex(where: { $0.id == chatID && $0.chatID == nil && $0.completedAt != nil }) {
                tasks[index].completedAt = nil
                tasks[index].dismissedAt = nil
                changed()
                return
            }
            // A completed task linked to a peer-hosted thread (e.g. MacBook on Studio's Desk): back to Ready.
            if let index = tasks.firstIndex(where: { $0.chatID == chatID && $0.chatHost != nil }) {
                tasks[index].completedAt = nil
                tasks[index].dismissedAt = nil
                changed()
                return
            }
        }
        guard let session = model?.sessions.first(where: { $0.id == chatID }) else { throw Failure(status: 404, message: "That session is gone.") }
        if session.record.archivedAt != nil { session.setArchived(false) }
        // Its newest task: one thread carries one task.
        if let index = tasks.firstIndex(where: { $0.chatID == chatID }) {
            tasks[index].completedAt = nil
            tasks[index].dismissedAt = nil
        }
        changed()
    }

    /// Dismiss a single card from Done without touching its archived session. Keeps the record
    /// until `doneWindow` expires so source deduplication won't re-import it.
    func dismissDone(_ id: UUID) throws {
        let now = Self.wholeSeconds()
        var matched = false
        for index in tasks.indices where tasks[index].completedAt != nil && tasks[index].dismissedAt == nil && (tasks[index].id == id || tasks[index].chatID == id) {
            tasks[index].dismissedAt = now
            matched = true
        }
        guard matched else { throw Failure(status: 404, message: "That completed card is already gone.") }
        changed()
    }

    /// Dismiss all cards in Done (or only those matching `ids`, e.g. under a scope filter) without
    /// touching their archived sessions. Returns the number of dismissed cards.
    @discardableResult
    func clearDone(_ ids: [UUID]? = nil) -> Int {
        let filter = ids.flatMap { $0.isEmpty ? nil : Set($0) }
        let now = Self.wholeSeconds()
        var count = 0
        for index in tasks.indices where tasks[index].completedAt != nil && tasks[index].dismissedAt == nil {
            if let filter {
                let matchesTask = filter.contains(tasks[index].id)
                let matchesChat = tasks[index].chatID.map { filter.contains($0) } ?? false
                guard matchesTask || matchesChat else { continue }
            }
            tasks[index].dismissedAt = now
            count += 1
        }
        if count > 0 { changed() }
        return count
    }

    /// What a task's source says now (`desk source`): every task with that source (or the one
    /// named) takes the status, and its card warns where the board disagrees. The number updated.
    @discardableResult
    func reportOrigin(_ body: Companion.DeskOriginReport) throws -> Int {
        guard let status = Self.clean(body.status) else { throw Failure(status: 400, message: "Say what the source's status is.") }
        let wanted = try body.ref.map { ref -> Companion.DeskOrigin in
            guard let parsed = DeskOriginRules.parse(ref) else { throw Failure(status: 400, message: "A source is clickup:<task id or link> or email:<message id>.") }
            return parsed
        }
        guard wanted != nil || body.task != nil else { throw Failure(status: 400, message: "Say which source or task.") }
        let sourceURL = try Self.clean(body.url).map(DeskOriginRules.sourceURL)
        let now = Self.wholeSeconds()
        var count = 0
        for index in tasks.indices {
            let matches = body.task.map { $0 == tasks[index].id }
                ?? (wanted.map { w in tasks[index].origin.map { $0.kind == w.kind && $0.id.lowercased() == w.id.lowercased() } ?? false } ?? false)
            guard matches else { continue }
            let outbound = ["sent", "posted", "email sent", "reply sent", "comment posted"].contains(status.lowercased())
                || (status.lowercased() == "answered" && (tasks[index].origin ?? wanted)?.kind == "email")
            let sentDraft = outbound && (tasks[index].draftReview != nil || tasks[index].sentDraftTurn != nil)
            if sentDraft, let wanted, let origin = tasks[index].origin, !DeskOriginRules.sameSource(origin, wanted) { continue }
            var didUpdate = false
            if sentDraft, tasks[index].isOpen, tasks[index].chatID != nil {
                // A verified Sent Items/ClickUp match is useful even without a saved source ID.
                tasks[index].markDraftSent()
                didUpdate = true
            }
            if var origin = tasks[index].origin ?? wanted, !origin.id.isEmpty {
                let newReply = origin.kind == "email" && status.lowercased() == "new reply"
                origin.status = String(status.prefix(60))
                origin.checkedAt = now
                if let title = Self.clean(body.title) { origin.title = String(title.prefix(200)) }
                if let sourceURL { origin.url = sourceURL }
                if newReply {
                    origin.replyFrom = Self.clean(body.replyFrom) ?? origin.replyFrom
                    origin.replyAt = now
                } else if origin.kind == "email" {
                    origin.replyFrom = nil; origin.replyAt = nil
                }
                tasks[index].origin = origin
                didUpdate = true
            } else if !sentDraft, body.resume == true, tasks[index].heldAt != nil, tasks[index].isOpen {
                // Held cards without a verified ClickUp/email ID (e.g. resolved by a sent email in Outlook)
                // still carry the short resolution reason on their note when taken off hold.
                let line = String(status.prefix(140))
                if let existing = Self.clean(tasks[index].note), !existing.contains(line) {
                    tasks[index].note = String("\(line) \u{00B7} \(existing)".prefix(300))
                } else {
                    tasks[index].note = line
                }
                didUpdate = true
            }
            guard didUpdate else { continue }
            if !sentDraft, body.resume == true, tasks[index].heldAt != nil, tasks[index].isOpen {
                tasks[index].heldAt = nil
                tasks[index].heldReason = nil
                // Unlinked cards returning to To do wait for Shelby rather than auto-starting.
                if tasks[index].chatID == nil { tasks[index].suggested = true }
            }
            count += 1
        }
        guard count > 0 else { throw Failure(status: 404, message: "No task on the Desk has that source.") }
        changed()
        return count
    }

    /// Write-back (Shelby's tap on a card's offer, plans/source-linked-tasks.md): asks an agent
    /// to make the change in the task's source, ClickUp or a reply to the email, with its
    /// connector. It goes to the task's open thread, else a new session in its Studio (or a loose
    /// one), named for it. Nothing changes outside Chatterbox until that agent does it; an email
    /// is only drafted. Answers the session it went to.
    func writeBack(_ id: UUID) throws -> ChatSession {
        guard let task = tasks.first(where: { $0.id == id }), let origin = task.origin else { throw Failure(status: 404, message: "That task has no source.") }
        guard task.heldAt == nil else { throw Failure(status: 409, message: "Resume this task before starting source work.") }
        let desk = snapshot()
        let checks: [Companion.DeskOriginCheck?] = desk.incoming.filter { $0.id == id }.map(\.check)
            + desk.needsYou.filter { $0.task == id }.map(\.check) + desk.working.filter { $0.task == id }.map(\.check)
            + (desk.ready ?? []).filter { $0.task == id }.map(\.check) + (desk.done ?? []).filter { $0.task == id }.map(\.check)
        guard let offer = checks.compactMap({ $0?.writeBack }).first else { throw Failure(status: 409, message: "Its source agrees with the board now.") }
        let text = Self.writeBackMessage(offer, origin: origin, task: task.text)
        if let chat = task.chatID, let session = model?.sessions.first(where: { $0.id == chat }), session.record.archivedAt == nil {
            sendFirstMessage(session, text)
            return session
        }
        let server = CompanionServer.shared
        let studio = task.proposed?.kind == "studio" ? task.proposed?.id : nil
        let session = try server.newSession(project: nil, studio: studio, backend: nil)
        session.setTitle(Self.title(offer))
        sendFirstMessage(session, text)
        return session
    }

    /// What a write-back asks the agent, with the source named so it can find it.
    static func writeBackMessage(_ offer: String, origin: Companion.DeskOrigin, task: String) -> String {
        let named = origin.title.map { "\u{201C}\($0)\u{201D}" } ?? ""
        let ref = "\(origin.kind):\(origin.id)"
        if origin.kind == "email" {
            return """
            \(offer) (from the Desk). The email \(named) has message id \(origin.id); the task here is \u{201C}\(task)\u{201D}. Read the newest reply with your mail connector and draft my reply in a draft block for me to review. Don't send it. Once it's answered, report it with `desk source \(ref) --status "answered"`.
            """
        }
        let link = origin.url.map { " (\($0))" } ?? ""
        return """
        \(offer) (from the Desk). The ClickUp task \(named)\(link) has id \(origin.id); the task here is \u{201C}\(task)\u{201D}. Make that change with your ClickUp connector and tell me when it's done, then report the new status with `desk source \(ref) --status "<its status>"`.
        """
    }

    /// Per-task sync (Shelby, 2026-12-02): asks an agent to check email (Outlook Inbox, filed mail,
    /// and Sent Items) and ClickUp ONLY for this specific task, update its Desk source status if
    /// anything changed, and report back concisely. Accepts a task ID or a linked/followed chat ID.
    /// Goes into the task's active thread when it has one, else a new session in its proposed place.
    func syncTask(_ id: UUID) throws -> ChatSession {
        let task = tasks.first(where: { $0.id == id })
            ?? model?.sessions.first(where: { $0.id == id }).flatMap { openTask(for: $0.id) }
        let targetID = task?.chatID ?? id
        let linkedSession = model?.sessions.first(where: { $0.id == targetID && $0.record.archivedAt == nil })
        guard task != nil || linkedSession != nil else {
            throw Failure(status: 404, message: "That task is gone.")
        }
        if let session = linkedSession {
            guard !session.isRunning else {
                throw Failure(status: 409, message: "That session is already working. Sync it once it finishes.")
            }
            let title = task?.text ?? CompanionMapper.heading(session).title
            let text = Self.syncMessage(title: title, note: task?.note, origin: task?.origin,
                                        taskID: task?.id, heldReason: task?.heldReason, isHeld: task?.heldAt != nil,
                                        review: task?.draftReview)
            sendFirstMessage(session, text)
            return session
        }
        guard let task else { throw Failure(status: 404, message: "That task is gone.") }
        let text = Self.syncMessage(title: task.text, note: task.note, origin: task.origin,
                                    taskID: task.id, heldReason: task.heldReason, isHeld: task.heldAt != nil)
        let server = CompanionServer.shared
        let studio = task.proposed?.kind == "studio" ? task.proposed?.id : nil
        let project = task.proposed?.kind == "project" ? task.proposed?.id : nil
        let session = try server.newSession(project: project, studio: studio, backend: nil)
        session.setTitle(Self.title("Sync: \(task.text)"))
        sendFirstMessage(session, text)
        return session
    }

    private static let syncPrefix = "Sync updates from my email and ClickUp just for this task"

    /// Focused, read-only prompt to check email and ClickUp only for one Desk task.
    static func syncMessage(title: String, note: String? = nil, origin: Companion.DeskOrigin? = nil,
                            taskID: UUID? = nil, heldReason: String? = nil, isHeld: Bool = false,
                            review: DraftReview? = nil) -> String {
        var lines: [String] = [
            "\(syncPrefix): \u{201C}\(title)\u{201D}."
        ]
        if let note = clean(note) {
            lines.append("Desk note: \(note)")
        }
        if let origin {
            let ref = "\(origin.kind):\(origin.id)"
            let named = origin.title.map { " (\u{201C}\($0)\u{201D})" } ?? ""
            let link = origin.url.map { " \u{2014} \($0)" } ?? ""
            let lastStatus = origin.status.map { "; last recorded status: \($0)" } ?? ""
            lines.append("Linked source: \(ref)\(named)\(link)\(lastStatus).")
        }
        if isHeld {
            let reason = heldReason == "response" ? "Waiting for response" : "On hold"
            lines.append("Current Desk status: \(reason).")
        }
        lines.append("""
        Check ONLY this task (do not sweep unrelated inbox or ClickUp items):
        1. ClickUp: check the task's current status, assignees, due date, and recent comments/replies (if you have a task ID, fetch it directly even if closed/complete; otherwise search ClickUp by this task's name or keywords).
        2. Email (Outlook): search Inbox, filed/archived folders, and Sent Items for recent threads, replies, approvals, or deliverables already sent about this task.
        3. Read-only: do NOT send or draft email, do NOT post ClickUp comments or modify ClickUp tasks, and do NOT complete or archive this Desk card.
        """)
        if let taskID {
            let refHint = origin.map { "\($0.kind):\($0.id) " } ?? ""
            if isHeld {
                lines.append("4. Desk status: if you find a status change or new reply, update it with `desk source \(refHint)--task \(taskID.uuidString) --status \"<short status>\"` (add `--from \"<name>\"` for `--status \"new reply\"`, and add `--resume` if this held task is now resolved or unblocked by a subsequent reply or ClickUp completion).")
            } else {
                lines.append("4. Desk status: if you find a status change, verified ClickUp/email link, or new reply, update it with `desk source \(refHint)--task \(taskID.uuidString) --status \"<short status>\"` (add `--url \"<verified link>\"` if newly verified, or `--from \"<name>\"` for `--status \"new reply\"`).")
            }
            if let review {
                let subject = review.subject ?? origin?.title ?? title
                let since = ISO8601DateFormatter().string(from: review.changedAt)
                lines.append("Check whether Shelby sent the draft for \(subject) since \(since). Only after verifying the exact outgoing message in Sent Items or her posted ClickUp comment, run `desk source --task \(taskID.uuidString) --status sent` without --resume. A missing draft, an older message or another person's reply is insufficient.")
            } else if isHeld && heldReason == "response" {
                lines.append("Shelby's own outbound message starts the wait. Never resume from that message alone. Resume only for a subsequent response or independent resolution.")
            }
            lines.append("5. Summarize concisely what changed (who wrote what and when, any new feedback, approvals, or deadlines) \u{2014} or say clearly if there are no new updates in email or ClickUp.")
        } else {
            lines.append("4. Summarize concisely what changed (who wrote what and when, any new feedback, approvals, or deadlines) \u{2014} or say clearly if there are no new updates in email or ClickUp.")
        }
        return lines.joined(separator: "\n")
    }

    /// Mark done: a task without an active linked thread (To do or unlinked On hold) goes straight to Done.
    func markDone(_ id: UUID) throws {
        guard let index = tasks.firstIndex(where: { task in
            task.id == id && (isToDo(task) || (task.isOpen && task.heldAt != nil && (task.chatID == nil || (task.chatHost == nil && model?.sessions.contains(where: { $0.id == task.chatID }) != true))))
        }) else { throw Failure(status: 404, message: "That request is gone.") }
        tasks[index].chatID = nil
        tasks[index].chatHost = nil
        tasks[index].heldAt = nil
        tasks[index].heldReason = nil
        tasks[index].suggestedDoneReason = nil
        tasks[index].completedAt = Self.wholeSeconds()
        tasks[index].dismissedAt = nil
        changed()
    }

    /// Remove (Ignore): a task to do leaves the Desk.
    func ignore(_ id: UUID) throws {
        guard tasks.contains(where: { $0.id == id && isToDo($0) }) else { throw Failure(status: 404, message: "That request is gone.") }
        tasks.removeAll { $0.id == id }
        changed()
    }

    /// Starts a task to do where it was proposed, or in `body.place`: a new chat in a Studio, a
    /// new work thread of a project's session (it reports back there), or a loose session, on the
    /// agent and model chosen (else as a new one there would start). It's named from the request,
    /// which becomes its first message (with the note, labelled), and the task is linked to it.
    /// With `body.continueChat`, the request is that session's next message instead (queued while
    /// it works), nothing new starts, and the task is linked to it; a session carrying another
    /// open task is refused unless `body.replace` (that task goes back to To do). The agent and
    /// model given switch that session first, as Session Settings would.
    func start(_ id: UUID, _ body: Companion.DeskStartRequest = .init(), auto: Bool = false) throws -> ChatSession {
        guard let index = tasks.firstIndex(where: { $0.id == id && isToDo($0) }) else { throw Failure(status: 404, message: "That request is gone.") }
        // Renamed in Start's step (Shelby, November 24): the task and its thread take the name.
        if let title = Self.clean(body.title), title != tasks[index].text { tasks[index].text = String(title.prefix(500)) }
        let request = tasks[index].request
        if let chat = body.continueChat {
            guard let session = model?.sessions.first(where: { $0.id == chat }), session.record.archivedAt == nil else {
                throw Failure(status: 404, message: "That session is gone.")
            }
            guard !isAgentSession(session) else {
                throw Failure(status: 409, message: "Desk tasks start in their own thread rather than a Hub Agent chat.")
            }
            guard !session.isRestartingThread else {
                throw Failure(status: 409, message: "That session is reconnecting. Try again when it's ready.")
            }
            // The model chosen for it, as Session Settings would switch it, before it's sent.
            let settings = Companion.SettingsRequest(backend: Self.clean(body.agent)?.lowercased(), model: Self.clean(body.model),
                                                     effort: Self.clean(body.effort), openModel: Self.clean(body.openModel))
            if let agent = settings.backend {
                guard let chosen = Backend(rawValue: agent) else { throw Failure(status: 400, message: "The agent is claude, codex or gemini.") }
                // Its agent changes only between replies.
                if chosen != session.record.backend, session.isRunning {
                    throw Failure(status: 409, message: "That session is working. Its agent can change once it's done.")
                }
            }
            try canCarry(session, replacing: body.replace == true)
            if settings.backend != nil || settings.model != nil || settings.effort != nil || settings.openModel != nil {
                CompanionMapper.apply(settings, to: session)
            }
            link(id, to: session.id)
            save()
            sendFirstMessage(session, Self.message(request))
            changed()
            return session
        }
        guard let place = body.place ?? request.proposed else {
            throw Failure(status: 400, message: "Choose where this goes: a Studio, a project, or a loose session.")
        }
        var backend: Backend?
        if let agent = Self.clean(body.agent) {
            guard let chosen = Backend(rawValue: agent.lowercased()) else { throw Failure(status: 400, message: "The agent is claude, codex or gemini.") }
            backend = chosen
        }
        let server = CompanionServer.shared
        let session: ChatSession
        switch place.kind {
        case "studio":
            guard let studio = place.id else { throw Failure(status: 404, message: "That Studio is gone.") }
            session = try server.newSession(project: nil, studio: studio, backend: backend)
            session.setTitle(Self.title(request.text))
        case "project":
            guard let id = place.id, let project = model?.sessions.first(where: { $0.id == id && $0.record.archivedAt == nil }),
                  project.record.projectFolder != nil else {
                throw Failure(status: 404, message: "That project's session is gone.")
            }
            // A work thread of the project's session: it starts on its agent (another one is
            // switched to before anything's sent), and reports back there.
            session = try newWorkThread(of: project, title: Self.title(request.text))
            if let backend, backend != session.record.backend { session.setBackend(backend) }
        case "hub":
            guard let hubID = place.id, let hub = model?.hub(hubID), hub.archivedAt == nil else {
                throw Failure(status: 404, message: "That Hub is gone.")
            }
            #if CHATTERBOX_HEADLESS
            session = try model!.newChat(in: hub, backend: backend)
            #else
            session = model!.newChat(in: hub, backend: backend)
            #endif
            session.setTitle(Self.title(request.text))
        case "loose":
            session = try server.newSession(project: nil, studio: nil, backend: backend)
            session.setTitle(Self.title(request.text))
        default:
            throw Failure(status: 400, message: "A place is a studio, a project, a hub, or loose.")
        }
        // The model chosen, before anything's sent.
        let settings = Companion.SettingsRequest(model: Self.clean(body.model), effort: Self.clean(body.effort), openModel: Self.clean(body.openModel))
        if settings.model != nil || settings.effort != nil || settings.openModel != nil { CompanionMapper.apply(settings, to: session) }
        // Linked (and saved so) before it's sent, so a request is never started twice.
        link(id, to: session.id)
        if auto, let index = tasks.firstIndex(where: { $0.id == id }) { tasks[index].autoStarted = true }
        save()
        // A work thread waits to start while the Mac is under pressure (ChatSession+Pressure).
        let first = auto ? Self.autoPreface(request) + Self.message(request) : Self.message(request)
        session.sendFirstOrHold(first) { sendFirstMessage(session, $0) }
        if let front = session.record.workOf.flatMap({ id in model?.sessions.first { $0.id == id } }) { front.noteWorkStarted(session) }
        changed()
        return session
    }

    // MARK: - Tasks and threads (plans/work-threads.md)

    /// Link a thread (from a To do card): the task is done in that thread. One that carries
    /// another open task is refused unless `replace`: then that task goes back to To do.
    func link(_ id: UUID, _ body: Companion.DeskLinkRequest) throws {
        guard let task = tasks.first(where: { $0.id == id }), task.isOpen else { throw Failure(status: 404, message: "That task is gone.") }
        guard let session = model?.sessions.first(where: { $0.id == body.chatID }), session.record.archivedAt == nil else {
            throw Failure(status: 404, message: "That session is gone.")
        }
        guard !isAgentSession(session) else {
            throw Failure(status: 409, message: "Desk tasks live in their own thread rather than a Hub Agent chat.")
        }
        guard task.chatID != session.id else { return }
        try canCarry(session, replacing: body.replace == true)
        link(id, to: session.id)
        changed()
    }

    /// Unlink: the task goes back to To do; its thread carries on as a thread.
    func unlink(_ id: UUID) throws {
        guard let index = tasks.firstIndex(where: { $0.id == id }), tasks[index].isOpen else { throw Failure(status: 404, message: "That task is gone.") }
        tasks[index].chatID = nil
        tasks[index].chatHost = nil
        tasks[index].linkedAt = nil
        changed()
    }

    /// Make this a task (from a thread): a new task, already linked, named `text` or else the
    /// thread's title, in `body.place` or else the thread's place. Never spawns a new thread.
    @discardableResult
    func makeTask(_ body: Companion.DeskTaskRequest, source: String = "you") throws -> UUID {
        let localSession = model?.sessions.first(where: { $0.id == body.chatID && $0.record.archivedAt == nil })
        let remoteHost = localSession == nil ? Self.clean(body.chatHost) : nil
        if let session = localSession {
            try canCarry(session, replacing: false)
        } else if remoteHost != nil {
            if let other = openTask(for: body.chatID) {
                if other.heldAt != nil {
                    throw Failure(status: 409, message: "That thread carries a task on hold. Resume it before replacing its task.")
                }
                throw Failure(status: 409, message: "That thread already carries a task: \u{201C}\(Self.short(other.text, limit: 80))\u{201D}.")
            }
        } else {
            throw Failure(status: 404, message: "That session is gone.")
        }
        let follow = body.follow == true
        let fallbackTitle = localSession.map { (follow ? Self.threadName($0) : nil) ?? $0.title } ?? "Untitled chat"
        let text = Self.clean(body.text).map { String($0.prefix(4_000)) } ?? fallbackTitle
        let note = Self.clean(body.note).map { String($0.prefix(4_000)) }
        let goal = Self.clean(body.goal).map { String($0.prefix(4_000)) }
        let proposed: Companion.DeskPlace?
        if let name = Self.clean(body.place) {
            if ["loose", "loose session", "none", "no place"].contains(name.lowercased()) {
                proposed = Self.loose
            } else if let match = PlaceSuggestion.named(name, among: choices()) {
                proposed = Self.place(match)
            } else if remoteHost != nil {
                proposed = Companion.DeskPlace(kind: "project", id: nil, name: name, detail: nil)
            } else {
                throw Failure(status: 404, message: "No single Studio or project is called \(name).")
            }
        } else {
            proposed = localSession.flatMap { place(of: $0) }
        }
        var origin: Companion.DeskOrigin?
        if let ref = Self.clean(body.origin) {
            guard let parsed = DeskOriginRules.parse(ref) else {
                throw Failure(status: 400, message: "A source is clickup:<task id or link> or email:<message id>.")
            }
            origin = parsed
        } else {
            origin = DeskOriginRules.clickUp(in: (note ?? "") + "\n" + text)
        }
        if let title = Self.clean(body.originTitle) { origin?.title = String(title.prefix(200)) }
        if let url = Self.clean(body.originURL) {
            guard origin != nil else { throw Failure(status: 400, message: "Give the source reference with its link.") }
            origin?.url = try DeskOriginRules.sourceURL(url)
        }
        var task = TaskRecord(.init(id: UUID(), text: text, source: source, createdAt: Self.wholeSeconds(), proposed: proposed, note: note, goal: goal, origin: origin))
        task.chatID = body.chatID
        task.chatHost = remoteHost
        task.linkedAt = task.createdAt
        if follow { task.followsThread = true }
        tasks.insert(task, at: 0)
        changed()
        return task.id
    }

    /// To do: open, and not linked (or linked to a local thread that's gone; peer-hosted threads stay linked).
    func isToDo(_ task: TaskRecord) -> Bool {
        guard task.isOpen, task.heldAt == nil else { return false }
        guard let id = task.chatID else { return true }
        if task.chatHost != nil { return false }
        return model?.sessions.contains { $0.id == id } != true
    }

    /// Holding never interrupts a reply. Only an explicit resume clears this saved pause.
    /// `reason` "response": waiting for someone's reply. Holding a held task again only
    /// changes its reason.
    func hold(_ id: UUID, reason: String? = nil) throws {
        let reason = reason == "response" ? reason : nil
        guard let index = tasks.firstIndex(where: { $0.id == id && $0.isOpen }) else {
            throw Failure(status: 404, message: "That open task is gone.")
        }
        if tasks[index].heldAt != nil {
            if tasks[index].heldReason != reason { tasks[index].heldReason = reason; changed() }
            return
        }
        if let chat = tasks[index].chatID, let session = model?.sessions.first(where: { $0.id == chat }) {
            guard session.record.archivedAt == nil else { throw Failure(status: 409, message: "That task is already complete.") }
            guard !session.isRunning && !session.isWorkingOn && session.record.pressureHold == nil else {
                throw Failure(status: 409, message: "That reply is still active. Put the task on hold once it finishes.")
            }
        }
        if reason == "response", tasks[index].draftReview?.ready == true {
            tasks[index].markDraftSent()
        } else {
            tasks[index].heldAt = Self.wholeSeconds()
            tasks[index].heldReason = reason
        }
        changed()
    }

    func resume(_ id: UUID) throws {
        guard let index = tasks.firstIndex(where: { $0.id == id && $0.isOpen }) else {
            throw Failure(status: 404, message: "That open task is gone.")
        }
        guard tasks[index].heldAt != nil else { return }
        tasks[index].heldAt = nil
        tasks[index].heldReason = nil
        changed()
    }

    /// Saves a Studio or project tag on an open Desk task (To do or On hold) so it persists across devices.
    func setPlace(_ id: UUID, _ place: Companion.DeskPlace?) throws {
        guard let index = tasks.firstIndex(where: { $0.id == id && $0.isOpen }) else {
            throw Failure(status: 404, message: "That open task is gone.")
        }
        let resolved: Companion.DeskPlace?
        if let place {
            if place.kind == "loose" {
                resolved = Self.loose
            } else {
                let all = choices()
                if let pid = place.id, let match = all.first(where: { $0.id == pid && $0.kind.rawValue == place.kind }) ?? all.first(where: { $0.id == pid }) {
                    resolved = Self.place(match)
                } else if let match = PlaceSuggestion.named(place.name, among: all) {
                    resolved = Self.place(match)
                } else {
                    throw Failure(status: 404, message: "That Studio or project is gone.")
                }
            }
        } else {
            resolved = nil
        }
        guard tasks[index].proposed != resolved else { return }
        tasks[index].proposed = resolved
        changed()
    }

    /// Saves or clears the combined goal on any open Desk task so it persists across devices.
    func setGoal(_ id: UUID, _ goal: String?) throws {
        guard let index = tasks.firstIndex(where: { $0.id == id && $0.isOpen }) else {
            throw Failure(status: 404, message: "That open task is gone.")
        }
        let cleaned = Self.clean(goal).map { String($0.prefix(4_000)) }
        guard tasks[index].goal != cleaned else { return }
        tasks[index].goal = cleaned
        changed()
    }

    private var heldItems: [Companion.DeskHeld] {
        tasks.filter { $0.isOpen && $0.heldAt != nil }.map { task in
            let session = task.chatID.flatMap { id in model?.sessions.first { $0.id == id } }
            return Companion.DeskHeld(id: task.id, text: task.text, heldAt: task.heldAt!,
                place: session.flatMap { placeName($0) } ?? task.proposed?.name,
                chatID: session?.id ?? (task.chatHost != nil ? task.chatID : nil), note: task.note,
                goal: task.goal, reason: task.heldReason,
                agentID: task.agentID, agentName: agentName(for: task.agentID),
                lastUpdatedByAgentAt: task.lastUpdatedByAgentAt, lastAgentNote: task.lastAgentNote,
                suggestedDoneReason: task.suggestedDoneReason)
        }.sorted { $0.heldAt == $1.heldAt ? $0.id.uuidString < $1.id.uuidString : $0.heldAt > $1.heldAt }
    }

    /// The open task a thread carries.
    func openTask(for chatID: UUID) -> TaskRecord? { tasks.first { $0.chatID == chatID && $0.isOpen } }

    /// Whether `session` can carry a task: not a sidequest or automation run, and not one
    /// carrying another open task, unless that one may go back to To do (`replacing`).
    private func canCarry(_ session: ChatSession, replacing: Bool) throws {
        guard session.record.sidequestOf == nil, session.record.automationID == nil else {
            throw Failure(status: 409, message: "Sidequests and automation runs report to their session; they aren't tasks.")
        }
        guard let other = openTask(for: session.id) else { return }
        guard other.heldAt == nil else { throw Failure(status: 409, message: "That thread carries a task on hold. Resume it before replacing its task.") }
        guard replacing else {
            throw Failure(status: 409, message: "That thread already carries a task: \u{201C}\(Self.short(other.text, limit: 80))\u{201D}. Link it anyway to send that one back to To do.")
        }
        if let index = tasks.firstIndex(where: { $0.id == other.id }) { tasks[index].chatID = nil; tasks[index].chatHost = nil; tasks[index].linkedAt = nil }
    }

    private func link(_ id: UUID, to chatID: UUID) {
        guard let index = tasks.firstIndex(where: { $0.id == id }) else { return }
        tasks[index].chatID = chatID
        tasks[index].chatHost = nil
        tasks[index].linkedAt = Self.wholeSeconds()
    }

    /// What a task named after its thread is called: the thread's name once it has one of its
    /// own (given, or named from the first message), else its first message's first line; nil
    /// while there's neither (a new sidechat, before its first message).
    static func threadName(_ session: ChatSession) -> String? {
        let title = session.title
        let untitled = title == "New chat"
            || (session.record.sidechatOf != nil && title.hasPrefix("Sidechat") && title.contains(" \u{00B7} "))
        if !untitled { return title }
        if !session.historyLoaded {
            if let preview = session.listSummary?.preview, !preview.isEmpty {
                return preview.count > 80 ? String(preview.prefix(79)) + "\u{2026}" : preview
            }
            guard session.hasMessages else { return nil }
            session.ensureHistory()
        }
        guard let first = session.items.first(where: { $0.kind == .user && $0.automatic != true && !$0.text.isEmpty }) else { return nil }
        let line = first.text.split(separator: "\n").first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        guard !line.isEmpty else { return nil }
        return line.count > 80 ? String(line.prefix(79)) + "\u{2026}" : line
    }

    /// A thread was deleted: its open task goes back to To do, and a done one goes.
    func threadDeleted(_ chatID: UUID) {
        guard tasks.contains(where: { $0.chatID == chatID }) else { return }
        tasks.removeAll { $0.chatID == chatID && !$0.isOpen }
        for index in tasks.indices where tasks[index].chatID == chatID { tasks[index].chatID = nil; tasks[index].chatHost = nil; tasks[index].linkedAt = nil }
        changed()
    }

    /// A work thread of `front` (plans/work-threads.md): a fresh thread in its folder, started
    /// with `brief` as its first message, on the front thread's agent and model unless `agent`
    /// or `model` say otherwise, carrying its own task (linked, in the front thread's place),
    /// reporting back when it finishes. Only from a thread that isn't one itself, a sidequest or
    /// an automation run.
    /// Resolve only catalog entries belonging to this caller. Never treat an
    /// arbitrary path or a partial title match as permission to change folders.
    func resolveWorkPlace(_ requested: String, from front: ChatSession) throws -> WorkDestination {
        guard let model, let name = Self.clean(requested) else {
            throw Failure(status: 400, message: "Name the destination Space.")
        }
        var hubs = [Hub]()
        if let id = front.record.agentID {
            guard let agent = agent(id: id) else { throw Failure(status: 403, message: "Unknown agent.") }
            hubs = agent.effectiveScopes.compactMap(hubForScope)
        } else if let id = front.record.hubID, let hub = model.activeHubs.first(where: { $0.id == id }) {
            hubs = [hub]
        }
        let names = Self.workSpaceNames()
        var hits = [String:WorkDestination]()
        for hub in hubs {
            let root = RuntimePaths.normalize(hub.folder)
            var candidates = [String:String]()
            for space in hub.spokes where space.kind == .project {
                let path = space.normalizedTarget
                candidates[path] = space.label ?? (path as NSString).lastPathComponent
            }
            for (key, label) in names where key.hasPrefix("project:" + root + "/") {
                candidates[String(key.dropFirst(8))] = label
            }
            for (path, label) in candidates {
                let display = names["project:" + path] ?? label
                guard [display,label,(path as NSString).lastPathComponent].contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) else { continue }
                let url = URL(fileURLWithPath: path)
                var isDir: ObjCBool = false
                guard path == url.standardizedFileURL.path,
                      url.resolvingSymlinksInPath().path == path,
                      FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else { continue }
                hits[path] = WorkDestination(hub: hub, folder: path, name: display)
            }
        }
        guard hits.count == 1, let result = hits.values.first else {
            throw Failure(status: 400, message: hits.isEmpty ? "No available Space named “\(name)” in this Hub." : "Several Spaces match “\(name)”. Use a unique folder name.")
        }
        return result
    }

    private static func workSpaceNames() -> [String:String] {
        guard let data = try? Data(contentsOf: RuntimePaths.data.appendingPathComponent("SpaceNames.json")) else { return [:] }
        return (try? JSONDecoder().decode([String:String].self, from: data)) ?? [:]
    }

    func startWork(from front: ChatSession, _ body: Companion.WorkStartRequest, source: String) throws -> ChatSession {
        guard front.record.archivedAt == nil else { throw Failure(status: 404, message: "That session is archived.") }
        guard front.record.workOf == nil else {
            throw Failure(status: 409, message: "A work thread doesn't start work threads of its own; report back instead (work report).")
        }
        guard front.record.sidequestOf == nil, front.record.automationID == nil else {
            throw Failure(status: 409, message: "Sidequests and automation runs can't start work threads.")
        }
        guard let title = Self.clean(body.title) else { throw Failure(status: 400, message: "Name the work thread.") }
        guard let brief = Self.clean(body.brief) else {
            throw Failure(status: 400, message: "Give the work thread a brief: what to do, what's decided, which files to read.")
        }
        guard brief.count <= 100_000 else { throw Failure(status: 400, message: "That brief is too long.") }
        var backend: Backend?
        if let agent = Self.clean(body.agent) {
            guard let chosen = Backend(rawValue: agent.lowercased()) else { throw Failure(status: 400, message: "The agent is claude, codex or gemini.") }
            backend = chosen
        }
        let destination = try body.place.map { try resolveWorkPlace($0, from: front) }
        let session = try newWorkThread(of: front, title: Self.title(title), destination: destination)
        if let backend, backend != session.record.backend { session.setBackend(backend) }
        if let model = Self.clean(body.model) { CompanionMapper.apply(.init(model: model), to: session) }
        var task = TaskRecord(.init(id: UUID(), text: String(title.prefix(4_000)), source: Self.clean(source) ?? "you",
                                    createdAt: Self.wholeSeconds(), proposed: place(of: destination == nil ? front : session)))
        task.chatID = session.id
        task.linkedAt = task.createdAt
        tasks.insert(task, at: 0)
        // Saved before it's sent, so the task is there when the thread starts working.
        save()
        // Made now, with its task; started once the Mac isn't under pressure (ChatSession+Pressure).
        session.sendFirstOrHold(brief) { sendFirstMessage(session, $0) }
        front.noteWorkStarted(session)
        changed()
        return session
    }

    private func newWorkThread(of front: ChatSession, title: String, destination: WorkDestination? = nil) throws -> ChatSession {
        guard let model else { throw Failure(status: 503, message: "Chatterbox is starting.") }
        let shown = model.selectedID
        defer { if let shown, model.sessions.contains(where: { $0.id == shown }) { model.selectedID = shown } }
        do { return try model.newWorkThread(of: front, title: title, destination: destination) } catch { throw Failure(status: 503, message: "Could not save the new work thread.") }
    }

    /// A front thread's work threads for its Work strip, newest first: open ones, and those
    /// done (archived) this week.
    func workThreads(of front: ChatSession) -> [Companion.WorkThread] {
        guard let model else { return [] }
        let now = Date()
        let names = Self.workSpaceNames()
        return model.sessions.filter { session in
            guard session.record.workOf == front.id else { return false }
            guard let archived = session.record.archivedAt else { return true }
            return now.timeIntervalSince(archived) < Self.doneWindow
        }
        .sorted { $0.record.createdAt > $1.record.createdAt }
        .map { session in
            let state = session.record.archivedAt != nil ? "done" : session.isWaitingOnYou ? "needsYou"
                : session.isWorkingOn ? "working" : "ready"
            let folder = session.workingFolder
            let place = names["project:" + folder] ?? session.record.hubID.flatMap { model.hub($0) }?.spokes.first(where: { $0.normalizedTarget == folder })?.label ?? (folder as NSString).lastPathComponent
            return .init(place: place, id: session.id, title: session.title, state: state, task: tasks.first { $0.chatID == session.id }?.id,
                         backend: session.record.backend.rawValue, updatedAt: session.record.updatedAt,
                         status: state == "working" ? session.lastActionSummary.map { Self.short($0, limit: 160) } : nil)
        }
    }

    /// The service socket's "work" operation, once the caller may: `action` start (a
    /// WorkStartRequest's fields) answers the work thread's ChatDetail; list, the front
    /// thread's work threads. Report is the session's own (ChatSession.reportWork).
    func workOperation(_ body: JSON, in session: ChatSession, agent: Bool) throws -> JSON {
        guard let model else { throw Failure(status: 503, message: "Chatterbox is starting.") }
        switch body["action"]?.string ?? "list" {
        case "list":
            let front = session.record.workOf.flatMap { id in model.sessions.first { $0.id == id } } ?? session
            return try .value(workThreads(of: front))
        case "start":
            guard let request = try? body.decode(Companion.WorkStartRequest.self) else { throw Failure(status: 400, message: "Name the work thread and give it a brief.") }
            let work = try startWork(from: session, request, source: agent ? session.record.backend.rawValue : "you")
            return try .value(CompanionMapper.detail(work, model: model))
        default:
            throw RuntimeFailure("unsupported_operation")
        }
    }

    /// The service socket's "desk" operation (the Mac app): `action` get, add, start, ignore,
    /// silence, unsilence, complete, reopen, link, unlink, makeTask, places, threads or options,
    /// with the companion API's bodies, plus `id` for start, ignore, link, unlink and threads
    /// (and `all` for threads). Replies as the companion API does: the Desk, a started
    /// session's ChatDetail, the places, the sessions to continue, or a new session's options
    /// in `place` (with `picks`, a SettingsRequest). An agent's request is from Claude (or
    /// Codex), never from Shelby.
    func operation(_ body: JSON, agent: Bool) throws -> JSON {
        switch body["action"]?.string ?? "get" {
        case "checkSources":
            guard !agent else { throw Failure(status: 403, message: "Only you can request a source check.") }
            try checkSources(includeNew: body["includeNew"]?.bool ?? true)
            return try .value(snapshot())
        case "get":
            var result = try JSON.value(snapshot()).object ?? [:]
            // Agent inventory includes every stored task, even hidden/older review and done.
            // When agentID + mine=true (or scope name) is passed, filter to that scope.
            var listed = tasks
            if body["mine"]?.bool == true,
               let aid = (body["agentID"]?.string ?? body["assistantID"]?.string).flatMap(UUID.init(uuidString:)),
               let deskAgent = agents.first(where: { $0.id == aid }) {
                listed = listed.filter { taskMatchesAgent($0, agent: deskAgent) }
                result["threads"] = try .value(scopeThreads(for: deskAgent))
            } else if let scope = Self.clean(body["scope"]?.string) {
                listed = listed.filter { taskMatchesScopeName($0, name: scope) }
            }
            result["tasks"] = try .value(listed)
            return .object(result)
        case "remind":
            // The always-on Desk agent's follow-up (plans/always-on-desk.md).
            guard let when = body["at"]?.string, let due = DeskTimers.parse(when) else {
                throw Failure(status: 400, message: "Give --at as an ISO date/time (2026-11-24T09:00) or +3d, +4h, +30m.")
            }
            let note = (body["note"]?.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let timer = DeskTimers.shared.add(task: body["task"]?.string, note: note.isEmpty ? "Check back" : String(note.prefix(500)), due: due)
            return ["id": .string(timer.id.uuidString), "due": .string(ISO8601DateFormatter().string(from: timer.due))]
        case "notify":
            let text = (body["text"]?.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { throw Failure(status: 400, message: "Say what to tell Shelby.") }
            DeskOutbox.shared.add(String(text.prefix(300)), urgent: body["urgent"]?.bool ?? false, task: body["task"]?.string)
            return ["queued": .bool(true)]
        case "places":
            return try .value(places())
        case "threads":
            let place = try body["place"].map { try $0.decode(Companion.DeskPlace.self) }
            return try .value(threads(for: try Self.requestID(body), place: place, all: body["all"]?.bool == true))
        case "options":
            guard let place = try? body["place"]?.decode(Companion.DeskPlace.self) else { throw Failure(status: 400, message: "Say which place.") }
            let picks = (try? body["picks"]?.decode(Companion.SettingsRequest.self)) ?? .init()
            // `chat`: as that session would run with the picks (Continue).
            let chat = body["chat"]?.string.flatMap(UUID.init(uuidString:))
            return try .value(options(for: place, picks: picks, chat: chat))
        case "add":
            guard var request = try? body.decode(Companion.DeskAddRequest.self) else { throw Failure(status: 400, message: "Say what needs doing.") }
            if agent { request.source = Backend.allCases.map(\.rawValue).contains(request.source ?? "") ? request.source : "claude" }
            let before = Set(tasks.map(\.id))
            let added = try add(request)
            var result = try JSON.value(snapshot()).object ?? [:]
            result["addition"] = ["id": .string(added.id.uuidString), "created": .bool(!before.contains(added.id))]
            return .object(result)
        case "origin":
            guard let report = try? body.decode(Companion.DeskOriginReport.self) else { throw Failure(status: 400, message: "Say which source and its status.") }
            try reportOrigin(report)
            return try .value(snapshot())
        case "writeBack":
            let session = try writeBack(try Self.requestID(body))
            guard let model else { throw Failure(status: 503, message: "Chatterbox is starting.") }
            return try .value(CompanionMapper.detail(session, model: model))
        case "sync":
            guard !agent else { throw Failure(status: 403, message: "Only Shelby can sync a task.") }
            let session = try syncTask(try Self.requestID(body))
            guard let model else { throw Failure(status: 503, message: "Chatterbox is starting.") }
            return try .value(CompanionMapper.detail(session, model: model))
        case "ignore":
            try ignore(try Self.requestID(body))
            return try .value(snapshot())
        case "markDone":
            try markDone(try Self.requestID(body))
            return try .value(snapshot())
        case "silence":
            guard let request = try? body.decode(Companion.DeskSilenceRequest.self) else { throw Failure(status: 400, message: "Say what to silence.") }
            silence(request)
            return try .value(snapshot())
        case "unsilence":
            guard let request = try? body.decode(Companion.DeskSilenceRequest.self) else { throw Failure(status: 400, message: "Say what to unsilence.") }
            unsilence(request)
            return try .value(snapshot())
        case "follow", "unfollow":
            // On the Desk without a task, or back off it (Shelby's switch in a session's menu).
            guard let request = try? body.decode(Companion.DeskSessionRequest.self) else { throw Failure(status: 400, message: "Say which session.") }
            setFollowed(request.chatID, body["action"]?.string == "follow")
            return try .value(snapshot())
        case "complete", "reopen":
            guard let request = try? body.decode(Companion.DeskSessionRequest.self) else { throw Failure(status: 400, message: "Say which session.") }
            if body["action"]?.string == "complete" { try complete(request.chatID) } else { try reopen(request.chatID) }
            return try .value(snapshot())
        case "dismissDone":
            let id = try body["chatID"]?.string.flatMap(UUID.init(uuidString:)) ?? Self.requestID(body)
            try dismissDone(id)
            return try .value(snapshot())
        case "clearDone":
            let request = try? body.decode(Companion.DeskClearDoneRequest.self)
            _ = clearDone(request?.ids)
            return try .value(snapshot())
        case "link":
            let id = try Self.requestID(body)
            guard let request = try? body.decode(Companion.DeskLinkRequest.self) else { throw Failure(status: 400, message: "Say which thread.") }
            try link(id, request)
            return try .value(snapshot())
        case "hold", "resume":
            guard !agent else { throw Failure(status: 403, message: "Only Shelby can put tasks on hold or resume them.") }
            let id = try Self.requestID(body)
            if body["action"]?.string == "hold" { try hold(id, reason: body["reason"]?.string) } else { try resume(id) }
            return try .value(snapshot())
        case "setPlace":
            guard !agent else { throw Failure(status: 403, message: "Only Shelby can re-tag a task's place.") }
            let id = try Self.requestID(body)
            let place = try body["place"].flatMap { value -> Companion.DeskPlace? in
                if case .null = value { return nil }
                return try value.decode(Companion.DeskPlace.self)
            }
            try setPlace(id, place)
            return try .value(snapshot())
        case "setGoal":
            let id = try Self.requestID(body)
            let goal = body["goal"]?.string
            try setGoal(id, goal)
            return try .value(snapshot())
        case "unlink":
            try unlink(try Self.requestID(body))
            return try .value(snapshot())
        case "makeTask":
            guard let request = try? body.decode(Companion.DeskTaskRequest.self) else { throw Failure(status: 400, message: "Say which thread.") }
            let who = agent ? (model?.sessions.first(where: { $0.id == request.chatID })?.record.backend.rawValue ?? "claude") : "you"
            let id = try makeTask(request, source: who)
            var result = try JSON.value(snapshot()).object ?? [:]
            result["addition"] = ["id": .string(id.uuidString), "created": .bool(true)]
            return .object(result)
        case "start":
            let id = try Self.requestID(body)
            guard let start = try? body.decode(Companion.DeskStartRequest.self) else { throw Failure(status: 400, message: "Bad place.") }
            let session = try self.start(id, start)
            guard let model else { throw Failure(status: 503, message: "Chatterbox is starting.") }
            return try .value(CompanionMapper.detail(session, model: model))
        case "createAgent", "createAssistant":
            guard !agent else { throw Failure(status: 403, message: "Only Shelby can create a Desk Agent.") }
            guard let request = try? body.decode(Companion.DeskAgentCreateRequest.self) else { throw Failure(status: 400, message: "Name the Agent and choose its scope.") }
            let created = try createAgent(request)
            var result = try JSON.value(snapshot()).object ?? [:]
            result["agent"] = try .value(created)
            return .object(result)
        case "updateAgent", "updateAssistant":
            guard !agent else { throw Failure(status: 403, message: "Only Shelby can edit a Desk Agent.") }
            let id = try Self.requestID(body)
            guard let request = try? body.decode(Companion.DeskAgentUpdateRequest.self) else { throw Failure(status: 400, message: "Invalid Agent changes.") }
            try updateAgent(id, request)
            return try .value(snapshot())
        case "deleteAgent", "deleteAssistant":
            guard !agent else { throw Failure(status: 403, message: "Only Shelby can remove a Desk Agent.") }
            let id = try Self.requestID(body)
            try deleteAgent(id)
            return try .value(snapshot())
        case "runAgent", "runAssistant":
            guard !agent else { throw Failure(status: 403, message: "Only Shelby can trigger an Agent run directly.") }
            let id = try Self.requestID(body)
            let automationID = body["automationID"]?.string.flatMap(UUID.init(uuidString:))
            let skillID = body["skillID"]?.string
            try runAgent(id, automationID: automationID, skillID: skillID)
            return try .value(snapshot())
        case "checkAgentWatchers":
            guard !agent else { throw Failure(status: 403, message: "Only Shelby can trigger Agent watchers directly.") }
            let id = try Self.requestID(body)
            let watcherID = body["watcherID"]?.string.flatMap(UUID.init(uuidString:))
            try checkAgentWatchers(id, watcherID: watcherID)
            return try .value(snapshot())
        case "agentMemory", "assistantMemory":
            let id = try Self.requestID(body)
            return try .value(agentMemory(id))
        case "writeAgentMemory", "writeAssistantMemory":
            guard !agent else { throw Failure(status: 403, message: "Only Shelby can write Agent memory through this action.") }
            let id = try Self.requestID(body)
            guard let request = try? body.decode(Companion.DeskAgentMemoryWriteRequest.self) else {
                throw Failure(status: 400, message: "Give path and content.")
            }
            return try .value(writeAgentMemory(id, path: request.path, content: request.content))
        case "setAgentAvatar", "setAssistantAvatar":
            guard !agent else { throw Failure(status: 403, message: "Only Shelby can update an Agent profile picture.") }
            let id = try Self.requestID(body)
            guard let b64 = body["data"]?.string, let data = Data(base64Encoded: b64) else {
                throw Failure(status: 400, message: "Give image data.")
            }
            try setAgentAvatar(id, data: data)
            return try .value(snapshot())
        case "deleteAgentAvatar", "deleteAssistantAvatar":
            guard !agent else { throw Failure(status: 403, message: "Only Shelby can remove an Agent profile picture.") }
            let id = try Self.requestID(body)
            try deleteAgentAvatar(id)
            return try .value(snapshot())
        case "adoptAutomation":
            guard !agent else { throw Failure(status: 403, message: "Only Shelby can assign automations to an Agent.") }
            guard let automationID = body["automationID"]?.string.flatMap(UUID.init(uuidString:)),
                  let agentID = (body["agentID"]?.string ?? body["assistantID"]?.string).flatMap(UUID.init(uuidString:)) else {
                throw Failure(status: 400, message: "Give automationID and agentID.")
            }
            try adoptAutomation(automationID, agentID: agentID)
            return try .value(snapshot())
        case "migrateUSAA":
            guard !agent else { throw Failure(status: 403, message: "Only Shelby can migrate existing Desk routines.") }
            let created = try migrateUSAAUpdates()
            var result = try JSON.value(snapshot()).object ?? [:]
            result["agent"] = try .value(created)
            return .object(result)
        case "updateTask":
            let id = try Self.requestID(body)
            guard let request = try? body.decode(Companion.DeskTaskUpdateRequest.self) else { throw Failure(status: 400, message: "Invalid task update.") }
            let ready = body["ready"]?.bool
            let requireChatID = body["requireChatID"]?.string.flatMap(UUID.init(uuidString:))
            try updateTask(id, request, ready: ready, requireChatID: requireChatID)
            var result = try JSON.value(snapshot()).object ?? [:]
            if let ready { result["draftReady"] = .bool(ready) }
            if let task = tasks.first(where: { $0.id == id }) {
                result["held"] = .bool(task.heldAt != nil)
                if let reason = task.heldReason { result["heldReason"] = .string(reason) }
            }
            return .object(result)
        case "suggestDone":
            let id = try Self.requestID(body)
            guard let request = try? body.decode(Companion.DeskSuggestDoneRequest.self) else { throw Failure(status: 400, message: "Give a reason for suggesting Done.") }
            try suggestDone(id, reason: request.reason, agentID: request.agentID)
            return try .value(snapshot())
        case "agentScopes":
            guard let agentID = (body["agentID"]?.string ?? body["assistantID"]?.string).flatMap(UUID.init(uuidString:)) else {
                throw Failure(status: 400, message: "Give agentID (CHATTERBOX_AGENT_ID).")
            }
            return try agentScopesInfo(agentID: agentID)
        case "requestScopeChange":
            guard let agentID = (body["agentID"]?.string ?? body["assistantID"]?.string).flatMap(UUID.init(uuidString:)) else {
                throw Failure(status: 400, message: "Give agentID (CHATTERBOX_AGENT_ID).")
            }
            let op = (body["operation"]?.string ?? "").lowercased()
            let place = body["place"]?.string ?? ""
            let reason = body["reason"]?.string
            return try requestAgentScopeChange(agentID: agentID, operation: op, place: place, reason: reason)
        default:
            throw RuntimeFailure("unsupported_operation")
        }
    }

    // MARK: - Building it

    /// Lightweight read-only map of open linked Desk card statuses by session ID, used by
    /// `CompanionMapper.chatList` so `/v1/chats` carries live Desk statuses without running
    /// a full `snapshot()` or touching disk.
    func openTaskStatuses(in model: AppModel) -> [UUID: String] {
        var openByChat: [UUID: TaskRecord] = [:]
        for task in tasks where task.isOpen {
            if let chatID = task.chatID, openByChat[chatID] == nil { openByChat[chatID] = task }
        }
        guard !openByChat.isEmpty else { return [:] }
        var result: [UUID: String] = [:]
        result.reserveCapacity(openByChat.count)
        let now = Date()
        for session in model.sessions {
            guard let task = openByChat[session.id] else { continue }
            if let status = openTaskStatus(for: session, task: task, now: now) {
                result[session.id] = status.rawValue
            }
        }
        return result
    }

    /// Lightweight read-only open Desk card status for a single session (nil when unlinked or Done).
    func openTaskStatus(for session: ChatSession) -> Companion.DeskCardStatus? {
        guard let task = tasks.first(where: { $0.isOpen && $0.chatID == session.id }) else { return nil }
        return openTaskStatus(for: session, task: task, now: Date())
    }

    private func openTaskStatus(for session: ChatSession, task: TaskRecord, now: Date) -> Companion.DeskCardStatus? {
        guard session.record.archivedAt == nil else { return nil }
        if session.record.agentID != nil && session.record.automationID == nil { return nil }
        if task.heldAt != nil { return .waiting }
        let allWaiting = waiting(in: session, now: now)
        if allWaiting.contains(where: { w in !silences.contains(where: w.silenced) }) {
            return .needsYou
        }
        if session.isRunning || task.draftReview?.ready == false
            || (session.isWorkingOn && task.draftReview == nil) {
            return .working
        }
        return .ready
    }

    /// What the Desk shows now. To do: tasks not linked (or whose thread is gone). Needs you:
    /// every thread waiting on Shelby, task or not. Working and Ready: threads carrying a task,
    /// by what they're doing. Done: tasks completed this week. Silences that no longer match
    /// anything waiting (or ready) go.
    private func current() -> Content {
        guard let model else { return Content(needsYou: [], incoming: requests, working: [], silenced: [], onHold: heldItems) }
        let now = Date()
        let byID = Dictionary(model.sessions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        if reconcile(byID, now: now) { scheduleSave() }
        var carried: [UUID: TaskRecord] = [:]
        for task in tasks where task.isOpen { if let chat = task.chatID, carried[chat] == nil { carried[chat] = task } }
        var needs: [(date: Date, item: Companion.DeskWaiting)] = []
        var silenced: [(date: Date, item: Companion.DeskWaiting)] = []
        var working: [(date: Date, item: Companion.DeskWorking)] = []
        var ready: [(date: Date, item: Companion.DeskReady)] = []
        var live = Set<Silence>()
        // Needs you: only sessions on the Desk, a task's or one followed (or their sidequests,
        // Sidechats and work threads).
        let onDesk = Self.onDesk(followed: followed, carrying: Set(carried.keys), byID: byID)
        for session in model.sessions where session.record.archivedAt == nil {
            // Permanent Desk Agents (Archie, SKD, Playbot) have their own Agents view and never
            // appear as Desk task cards in Active/Waiting.
            if session.record.agentID != nil && session.record.automationID == nil { continue }
            let task = carried[session.id]
            if task?.heldAt != nil { continue }
            if task == nil, !onDesk(session) { continue }
            let all = waiting(in: session, now: now)
            var shown: Waiting?
            for waiting in all {
                if let silence = silences.first(where: waiting.silenced) {
                    live.insert(silence)
                    silenced.append((waiting.date, waiting.item))
                } else if shown == nil {
                    shown = waiting
                }
            }
            if var shown {
                shown.item.task = task?.id
                shown.item.taskText = task?.text
                shown.item.goal = task?.goal
                shown.item.origin = task?.origin
                shown.item.autoStarted = task?.autoStarted
                shown.item.agentID = task?.agentID
                shown.item.agentName = agentName(for: task?.agentID)
                shown.item.lastUpdatedByAgentAt = task?.lastUpdatedByAgentAt
                shown.item.lastAgentNote = task?.lastAgentNote
                shown.item.suggestedDoneReason = task?.suggestedDoneReason
                shown.item.check = task.flatMap { DeskOriginRules.check($0.origin, column: .needsYou, since: $0.linkedAt ?? $0.createdAt) }
                needs.append((shown.date, shown.item))
            } else if !all.isEmpty || task == nil {
                // Waiting on something silenced is waiting, not working; a thread with no task
                // shows only when it needs Shelby.
                continue
            } else if session.isRunning || task?.draftReview?.ready == false
                        || (session.isWorkingOn && task?.draftReview == nil) {
                // A work thread between turns, waiting on its background work, is working too.
                let name = CompanionMapper.heading(session)
                working.append((session.record.turnStartedAt ?? session.record.updatedAt,
                                .init(id: session.id, title: name.title, place: placeName(session), subtitle: name.subtitle,
                                      activity: !session.isRunning && task?.draftReview?.ready == false ? "Draft in progress" : session.lastActionSummary.map { Self.short($0, limit: 160) },
                                      since: session.record.turnStartedAt ?? task?.draftReview?.changedAt,
                                      task: task?.id, taskText: task?.text, goal: task?.goal, origin: task?.origin,
                                      check: task.flatMap { DeskOriginRules.check($0.origin, column: .working, since: $0.linkedAt ?? $0.createdAt) },
                                      autoStarted: task?.autoStarted,
                                      agentID: task?.agentID, agentName: agentName(for: task?.agentID),
                                      lastUpdatedByAgentAt: task?.lastUpdatedByAgentAt, lastAgentNote: task?.lastAgentNote,
                                      suggestedDoneReason: task?.suggestedDoneReason)))
            } else {
                let finished = finished(session, task: task)
                if let silence = silences.first(where: { $0.kind == "ready" && $0.chatID == session.id && $0.itemID == finished.replyID }) {
                    live.insert(silence)
                } else {
                    ready.append((finished.date, finished.item))
                }
            }
        }
        // Remote peer-hosted linked tasks (e.g. a MacBook session tracked on Studio's Desk).
        for task in tasks where task.isOpen && task.heldAt == nil {
            guard let chat = task.chatID, let host = task.chatHost, byID[chat] == nil else { continue }
            let since = task.linkedAt ?? task.createdAt
            let readyText = task.lastAgentNote ?? task.note ?? "Tracked from \(host)"
            if let silence = silences.first(where: { $0.kind == "ready" && $0.chatID == chat && $0.itemID == chat && $0.text == readyText }) {
                live.insert(silence)
                continue
            }
            let item = Companion.DeskReady(
                id: chat,
                title: task.text,
                place: task.proposed?.name,
                subtitle: "On \(host)",
                text: readyText,
                finishedAt: since,
                task: task.id,
                taskText: task.text,
                goal: task.goal,
                origin: task.origin,
                check: DeskOriginRules.check(task.origin, column: .review, since: since),
                autoStarted: task.autoStarted,
                agentID: task.agentID,
                agentName: agentName(for: task.agentID),
                lastUpdatedByAgentAt: task.lastUpdatedByAgentAt,
                lastAgentNote: task.lastAgentNote,
                suggestedDoneReason: task.suggestedDoneReason,
                draftTitle: task.draftReview?.ready == true ? task.draftReview?.subject : nil
            )
            ready.append((since, item))
        }
        live.formUnion(silences.filter { carried[$0.chatID]?.heldAt != nil })
        if live.count < silences.count { silences.removeAll { !live.contains($0) } }
        // Done: tasks completed this week whose threads are still archived (and not dismissed).
        var done: [Companion.DeskDone] = []
        for task in tasks where task.dismissedAt == nil {
            // Done outside Chatterbox: no thread; Reopen sends it back to To do (its id as the session's).
            if let completed = task.completedAt, task.chatID == nil {
                done.append(.init(id: task.id, title: task.text, place: task.proposed?.name, subtitle: "Done outside Chatterbox", completedAt: completed,
                                  task: task.id, taskText: task.text, goal: task.goal, origin: task.origin,
                                  check: DeskOriginRules.check(task.origin, column: .done, since: completed)))
                continue
            }
            if let completed = task.completedAt, let chat = task.chatID, let host = task.chatHost, byID[chat] == nil {
                done.append(.init(id: chat, title: task.text, place: task.proposed?.name, subtitle: "On \(host)", completedAt: completed,
                                  task: task.id, taskText: task.text, goal: task.goal, origin: task.origin,
                                  check: DeskOriginRules.check(task.origin, column: .done, since: completed), autoStarted: task.autoStarted))
                continue
            }
            guard let completed = task.completedAt, let chat = task.chatID, let session = byID[chat], session.record.archivedAt != nil else { continue }
            let name = CompanionMapper.heading(session)
            done.append(.init(id: session.id, title: name.title, place: placeName(session), subtitle: name.subtitle, completedAt: completed,
                              task: task.id, taskText: task.text, goal: task.goal, origin: task.origin,
                              check: DeskOriginRules.check(task.origin, column: .done, since: completed), autoStarted: task.autoStarted))
        }
        // To do: not linked, or linked to a local thread that's gone (peer-hosted threads stay linked).
        let incoming = tasks.filter { task in
            task.isOpen && task.heldAt == nil && (task.chatID.map { byID[$0] == nil && task.chatHost == nil } ?? true)
        }.map { request(for: $0) }
        let linked = tasks.compactMap { task -> Companion.DeskTask? in
            guard let chat = task.chatID, byID[chat] != nil || task.chatHost != nil else { return nil }
            return .init(id: task.id, text: task.text, chatID: chat, chatHost: task.chatHost, goal: task.goal, completedAt: task.completedAt)
        }
        func newestFirst<T: Identifiable>(_ a: (date: Date, item: T), _ b: (date: Date, item: T)) -> Bool where T.ID == UUID {
            a.date != b.date ? a.date > b.date : a.item.id.uuidString < b.item.id.uuidString
        }
        return Content(needsYou: needs.sorted(by: newestFirst).map(\.item), incoming: incoming,
                       working: working.sorted(by: newestFirst).map(\.item), silenced: silenced.sorted(by: newestFirst).map(\.item),
                       ready: ready.sorted(by: newestFirst).enumerated().compactMap { index, entry in
                           index < Self.readyLimit || entry.item.draftTitle != nil ? entry.item : nil
                       },
                       done: done.map { (date: $0.completedAt, item: $0) }.sorted(by: newestFirst).map(\.item),
                       linked: linked, sourcePull: sourcePullState(), onHold: heldItems,
                       followed: followed.filter { byID[$0] != nil }.sorted { $0.uuidString < $1.uuidString },
                       agents: liveAgents(byID: byID))
    }

    /// Show on the Desk (or off it) for a session without a task: from the Mac's or phone's switch.
    func setFollowed(_ chatID: UUID, _ on: Bool) {
        if on { followed.insert(chatID) } else { followed.remove(chatID) }
        scheduleSave()
    }

    /// Whether a session reports to the Desk: it carries a task or was followed, or its parent
    /// (a sidequest's, Sidechat's or work thread's) does, a few levels up.
    static func onDesk(followed: Set<UUID>, carrying: Set<UUID>, byID: [UUID: ChatSession]) -> (ChatSession) -> Bool {
        { session in
            var current: ChatSession? = session
            for _ in 0..<4 {
                guard let here = current else { return false }
                if carrying.contains(here.id) || followed.contains(here.id) { return true }
                guard let parent = here.record.sidequestOf ?? here.record.workOf ?? here.record.sidechatOf, parent != here.id else { return false }
                current = byID[parent]
            }
            return false
        }
    }

    private func sourcePullState() -> Companion.DeskSourcePull {
        guard let routine = try? ProjectAutomations.deskSourceRoutine(in: ProjectAutomations.load()) else { return .init() }
        let state = ProjectAutomations.loadState()
        let latest = routine.compactMap { state[$0.id.uuidString] }.max { ($0.lastRun ?? .distantPast) < ($1.lastRun ?? .distantPast) }
        let thread = latest?.threadID.flatMap { id in model?.sessions.first { $0.id == id } }
        let result = thread.flatMap { sourceCheckResult($0.id) }
        let running = thread.map { $0.record.archivedAt == nil && ($0.isRunning || $0.record.pressureHold != nil || $0.isWaitingOnYou) } ?? false
        let problem: String?
        if let result, !result.complete { problem = "Check incomplete · " + result.unavailable.joined(separator: "; ") }
        else if !running, thread != nil, result == nil { problem = "Check incomplete · No saved Desk results. Check for updates to retry." }
        else { problem = nil }
        return .init(routineID: routine.first?.id, lastRequestedAt: latest?.lastRun, threadID: thread?.id,
                     isRunning: running, needsYou: (thread?.isWaitingOnYou ?? false) || problem != nil,
                     result: result, problem: problem)
    }

    /// A user tap reuses the configured intake, without a second scheduler or duplicate run.
    func checkSources(includeNew: Bool = true) throws {
        // Always on: the watchers look now; the agent runs on whatever they find.
        if AppPreferences.defaults.object(forKey: "deskAlwaysOn") as? Bool ?? false {
            Task { @MainActor in
                await ClickUpWatcher.shared.check()
                await MailWatcher.shared.check()
                DeskInbox.shared.wake(now: true)
                self.changed()
            }
            return
        }
        let routine: [ProjectAutomation]
        do { routine = try ProjectAutomations.deskSourceRoutine(in: ProjectAutomations.load()) }
        catch { throw Failure(status: 409, message: error.localizedDescription) }
        if sourcePullState().isRunning { return }
        _ = try CompanionServer.shared.runAutomation(routine[0].id, deskSources: true, includeNew: includeNew)
        changed()
    }

    /// Tasks follow their threads: one archived outside the board is done (when it was
    /// archived), one unarchived is open again, and done ones go after a week. True when
    /// something changed.
    private func reconcile(_ byID: [UUID: ChatSession], now: Date) -> Bool {
        var changed = false
        for index in tasks.indices {
            guard let chat = tasks[index].chatID, let session = byID[chat] else { continue }
            if let archived = session.record.archivedAt, tasks[index].completedAt == nil {
                tasks[index].completedAt = Date(timeIntervalSince1970: archived.timeIntervalSince1970.rounded(.down))
                tasks[index].heldAt = nil
                changed = true
            } else if session.record.archivedAt == nil, tasks[index].completedAt != nil {
                tasks[index].completedAt = nil
                tasks[index].dismissedAt = nil
                changed = true
            }
            if tasks[index].isOpen, tasks[index].heldAt == nil {
                switch review(for: tasks[index], in: session) {
                case .waiting(let turn):
                    tasks[index].markDraftSent(turn: turn)
                    changed = true
                case .review(let review):
                    if review != tasks[index].draftReview {
                        tasks[index].draftReview = review
                        if review != nil { tasks[index].sentDraftTurn = nil }
                        changed = true
                    }
                }
            }
            if tasks[index].followsThread == true, let name = Self.threadName(session), name != tasks[index].text {
                tasks[index].text = name
                changed = true
            }
        }
        let before = tasks.count
        tasks.removeAll { task in task.completedAt.map { now.timeIntervalSince($0) >= Self.doneWindow } ?? false }
        return changed || tasks.count < before
    }

    private struct DraftBlock {
        let email: Bool
        let subject: String?
    }

    private static func draftBlock(in text: String) -> DraftBlock? {
        guard let block = Prompts.extractDraftBlocks(in: text).last, let body = clean(block) else { return nil }
        let first = body.prefix { !$0.isNewline }
        let email = first.lowercased().hasPrefix("subject:")
        return DraftBlock(email: email, subject: email ? clean(String(first.dropFirst("subject:".count))) : nil)
    }

    static func draftSummary(in text: String) -> String? {
        guard let block = draftBlock(in: text) else { return nil }
        if let subject = block.subject { return short("Email draft: \(subject)", limit: 64) }
        return block.email ? "Email draft ready" : "Draft ready"
    }

    // Look only at provider-confirmed communication actions and the final answer
    // in this user turn. Browser clicks and composer autosaves are not evidence.
    private enum DraftSignal {
        case unverified
        case saved(String?)
        case delivered
        case discarded
    }

    /// Only a completed action, never a request like “send it” or “did you send it?”.
    private static func confirmsDelivery(_ text: String) -> Bool {
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "**", with: "").lowercased()
        let pattern = #"^(?:i(?:'ve|’ve| have)? (?:just )?)?(?:(?:sent|posted)(?: (?:it|that|this|(?:the |my )?(?:(?:clickup|outlook) )?(?:reply|email|message|comment|draft)))?|(?:the )?(?:reply|email|message|comment|draft) (?:was |has been )?(?:sent|posted))(?: myself| (?:in|via|on) (?:outlook|gmail|clickup))?[.!]?$"#
        return line.range(of: pattern, options: .regularExpression) != nil
    }

    private static func draftSignal(_ items: ArraySlice<DisplayItem>, revising: Bool) -> DraftSignal? {
        let reply = items.last { $0.kind == .assistant && $0.phase == .final }
        let text = reply?.text ?? ""
        // Outlook autosave and a successful create call can still produce an empty draft.
        let outlookCheck = items.last { $0.kind == .tool && $0.tool?.lowercased().contains("verify_outlook_draft") == true }
        let outlookSave = items.contains { item in
            guard item.kind == .tool, item.toolState == .done, let key = item.tool?.lowercased() else { return false }
            return (key.contains("outlook") || key.contains("microsoft365") || key.contains("microsoft_365")) &&
                (key.contains("draft") || key.contains("create_reply")) && !key.contains("verify_outlook_draft")
        }
        let readback = text.range(of: #"(?i)\b(?:reopened|re-opened|verified (?:it )?(?:in|from) drafts)\b"#, options:.regularExpression) != nil
        let failed = text.range(of: #"(?i)\b(?:draft|outlook)\b[^\n]{0,100}\b(?:blank|empty|unverified|did not persist|missing attachments?|verification failed)\b"#, options:.regularExpression) != nil
        // Most turns have neither a communication tool nor draft language.
        let tools = items.reversed().compactMap { item -> String? in
            guard item.kind == .tool, item.toolState == .done, let key = item.tool?.lowercased(),
                  ["outlook", "gmail", "mail", "clickup", "microsoft365", "microsoft_365"].contains(where: key.contains)
            else { return nil }
            let name = key.components(separatedBy: "/").last?.components(separatedBy: "__").last ?? key
            return name.replacingOccurrences(of: #"^(?:(?:outlook|gmail|mail|clickup|microsoft365|microsoft_365)_)+"#, with: "", options: .regularExpression)
                .replacingOccurrences(of: "_", with: "")
        }
        guard revising || outlookCheck != nil || !tools.isEmpty || text.contains("```") || text.prefix(500).localizedCaseInsensitiveContains("draft") else { return nil }
        let first = String(text.prefix(500)).replacingOccurrences(of: "**", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if first.range(of: #"(?i)^(?:I )?(?:discarded|deleted) (?:the )?draft\b|^(?:the )?draft (?:was |has been )?(?:deleted|discarded)\b"#, options: .regularExpression) != nil {
            return .discarded
        }
        let block = text.contains("```") ? draftBlock(in: text) : nil
        let subject = block?.subject
        for action in tools {
            switch action {
            case "deletedraft", "discarddraft": return .discarded
            case "senddraft", "sendmessage", "sendemail", "sendmail", "sendreply", "postcomment", "createcomment", "createtaskcomment", "replytocomment":
                return .delivered
            case "savedraft", "createdraft", "updatedraft", "createemaildraft", "createreplydraft", "createcommentdraft", "draftemail", "createforward", "createreply", "createreplyall":
                if failed || (outlookSave && !readback && outlookCheck?.toolState != .done) { return .unverified }
                return .saved(subject)
            default: continue
            }
        }
        if failed || (outlookCheck != nil && outlookCheck?.toolState != .done) { return .unverified }
        if outlookCheck?.toolState == .done { return .saved(subject) }
        if block != nil { return .saved(subject) }
        if revising && confirmsDelivery(first) { return .delivered }
        // Confirmations from agent-browser have no dedicated save event. Accept
        // an affirmative save report, never a proposal, quoted text or tool input.
        let confirmation = #"(?i)^(?:(?:I(?:'ve|’ve)? )?(?:saved|updated|created) (?:as )?(?:a |an |the |your )?(?:unsent )?(?:outlook |gmail |clickup |email |comment |reply )*draft\b(?! (?:plan|file|document|report|design|proposal)\b)|(?:the )?(?:outlook |gmail |clickup |email |comment |reply )*draft (?:is |was |has been )?(?:saved|updated)\b|(?:I )?saved [^\n.]{1,90} (?:to|in) (?:your )?(?:outlook |gmail )drafts\b)"#
        guard first.localizedCaseInsensitiveContains("draft"),
              first.range(of: confirmation, options: .regularExpression) != nil,
              first.range(of: #"(?i)\b(?:failed|couldn['’]t|unable|not saved|already sent|and (?:sent|posted)|I (?:sent|posted))\b"#, options: .regularExpression) == nil
        else { return nil }
        if !readback && (first.localizedCaseInsensitiveContains("outlook") ||
            first.range(of: #"(?i)^(?:the )?draft (?:is |was )?saved\b"#, options:.regularExpression) != nil) {
            return .unverified
        }
        let line = first.components(separatedBy: .newlines).first ?? ""
        let title = line.range(of: #"(?:[Dd]raft|[Ss]aved|[Ss]ubject|[Dd]rafts|Outlook|Gmail|ClickUp)\s*[:–—]\s*"#, options: .regularExpression)
            .flatMap { clean(String(line[$0.upperBound...])) }
        return .saved(title)
    }

    private enum DraftTransition {
        case review(DraftReview?)
        case waiting(UUID)
    }

    /// Lightweight per-session cache stamps so Desk polling neither re-scans unchanged
    /// loaded transcripts nor re-loads evicted idle sessions from disk.
    private struct SessionUnloadedStamp: Equatable {
        let updatedAt: Date
        let isRunning: Bool
        let pendingCount: Int
        let itemCount: Int
    }
    private struct SessionLoadedStamp: Equatable {
        let lastID: UUID?
        let lastTextLen: Int
        let lastPhase: DisplayItem.Phase?
    }
    private struct ReviewCacheKey: Equatable {
        let taskID: UUID
        let draftReview: DraftReview?
        let sentDraftTurn: UUID?
        let session: SessionUnloadedStamp
    }
    private struct FinishedReplySummary {
        let replyID: UUID?
        let replyTimestamp: Date?
        let firstSentence: String?
        let draftSubject: String?
        let assets: [Companion.DeskAsset]?
        let hasReply: Bool
    }
    private struct ReplyWaitValue {
        let date: Date
        let question: String
        let draftTitle: String?
        let itemID: UUID
    }
    private var reviewCache: [UUID: (key: ReviewCacheKey, loaded: SessionLoadedStamp?, result: DraftTransition)] = [:]
    private var finishedReplyCache: [UUID: (folder: String?, key: SessionUnloadedStamp, loaded: SessionLoadedStamp?, result: FinishedReplySummary)] = [:]
    private var replyWaitCache: [UUID: (key: SessionUnloadedStamp, loaded: SessionLoadedStamp?, result: ReplyWaitValue?)] = [:]

    private static func unloadedStamp(for session: ChatSession) -> SessionUnloadedStamp {
        SessionUnloadedStamp(
            updatedAt: session.record.updatedAt,
            isRunning: session.isRunning,
            pendingCount: session.pendingRequests.count,
            itemCount: session.historyLoaded ? session.items.count : (session.transcriptTotalCount ?? 0)
        )
    }

    private static func loadedStamp(for session: ChatSession) -> SessionLoadedStamp? {
        guard session.historyLoaded else { return nil }
        let last = session.items.last
        return SessionLoadedStamp(lastID: last?.id, lastTextLen: last?.text.count ?? 0, lastPhase: last?.phase)
    }

    private func review(for task: TaskRecord, in session: ChatSession) -> DraftTransition {
        let uStamp = Self.unloadedStamp(for: session)
        let lStamp = Self.loadedStamp(for: session)
        let key = ReviewCacheKey(taskID: task.id, draftReview: task.draftReview, sentDraftTurn: task.sentDraftTurn, session: uStamp)
        if let cached = reviewCache[session.id], cached.key == key,
           (lStamp == nil || cached.loaded == lStamp) {
            return cached.result
        }
        let result = Self.computeReview(for: task, in: session)
        reviewCache[session.id] = (
            ReviewCacheKey(taskID: task.id, draftReview: task.draftReview, sentDraftTurn: task.sentDraftTurn, session: Self.unloadedStamp(for: session)),
            Self.loadedStamp(for: session),
            result
        )
        return result
    }

    private static func computeReview(for task: TaskRecord, in session: ChatSession) -> DraftTransition {
        let old = task.draftReview
        if old == nil && session.isRunning { return .review(nil) }
        guard session.ensureHistory() else { return .review(old) }
        let items = session.items
        let user = items.lastIndex { $0.kind == .user && $0.automatic != true }
        let userID = user.map { items[$0].id }
        let turnID = userID ?? session.id
        if task.sentDraftTurn == turnID && old == nil { return .review(nil) }
        // Sync Updates runs inside the linked thread. A read-only check is
        // not a request for revisions. Its verified result goes through reportOrigin.
        if let user, items[user].text.hasPrefix(syncPrefix), items[user].text.contains(task.id.uuidString) {
            return .review(old)
        }
        let sameTurn = old?.userID == userID
        let explicit = sameTurn && old?.manual == true
        if !session.isRunning && session.pendingRequests.isEmpty {
            let turn = items.suffix(from: user.map { $0 + 1 } ?? items.startIndex)
            let signal = draftSignal(turn, revising: old != nil)
            switch signal {
            case .delivered:
                // A delivery unrelated to a draft must not park an ordinary task.
                guard let old else { return .review(nil) }
                if explicit, let date = turn.last?.timestamp, date < old.changedAt { return .review(old) }
                return .waiting(turnID)
            case .unverified:
                if explicit { return .review(old) }
                return .review(DraftReview(ready:false, userID:userID, subject:nil, changedAt:turn.last?.timestamp ?? session.record.updatedAt))
            case .discarded: return .review(nil)
            case .saved(let subject):
                if explicit { return .review(old) }
                let title = subject.map { short($0, limit: 120) }
                if sameTurn, old?.ready == true, old?.subject == title { return .review(old) }
                return .review(DraftReview(ready: true, userID: userID, subject: title,
                                           changedAt: turn.last?.timestamp ?? session.record.updatedAt))
            case nil:
                // The user may have sent the draft outside Chatterbox. A new
                // draft above wins if they also prepared a follow-up.
                if old != nil, !explicit, let user, confirmsDelivery(items[user].text) {
                    return .waiting(turnID)
                }
            }
        }
        guard let old else { return .review(nil) }
        if sameTurn { return .review(old) }
        return .review(DraftReview(ready: false, userID: userID, subject: nil, changedAt: session.record.updatedAt))
    }

    private func finished(_ session: ChatSession, task: TaskRecord?) -> Finished {
        let uStamp = Self.unloadedStamp(for: session)
        let lStamp = Self.loadedStamp(for: session)
        let summary: FinishedReplySummary
        if let cached = finishedReplyCache[session.id],
           cached.folder == session.workingFolder,
           cached.key == uStamp,
           (lStamp == nil || cached.loaded == lStamp) {
            summary = cached.result
        } else {
            session.ensureHistory()
            let last = session.items.last(where: { $0.kind == .user || ($0.kind == .assistant && $0.phase == .final) })
            let reply = last?.kind == .assistant ? last : nil
            let built = FinishedReplySummary(
                replyID: reply?.id,
                replyTimestamp: reply?.timestamp,
                firstSentence: reply.flatMap { ChatSession.firstSentence(of: $0.text, limit: 160) },
                draftSubject: reply.flatMap { Self.draftBlock(in: $0.text)?.subject },
                assets: reply.map { Self.assets(of: $0, folder: session.workingFolder) }.flatMap { $0.isEmpty ? nil : $0 },
                hasReply: reply != nil
            )
            finishedReplyCache[session.id] = (session.workingFolder, Self.unloadedStamp(for: session), Self.loadedStamp(for: session), built)
            summary = built
        }
        let name = CompanionMapper.heading(session)
        let review = task?.draftReview
        let date = review?.changedAt ?? summary.replyTimestamp ?? session.record.updatedAt
        let text: String
        if let review {
            let subject = review.subject ?? summary.draftSubject
            text = Self.short(subject ?? task?.origin?.title ?? task?.text ?? "Draft ready to review", limit: 120)
        } else {
            text = summary.firstSentence ?? (summary.hasReply ? "Finished its reply." : "No reply yet.")
        }
        let draftTitle = review?.ready == true ? "Draft ready to review" : nil
        return Finished(date: date, item: .init(id: session.id, title: name.title, place: placeName(session), subtitle: name.subtitle,
                                                text: text, finishedAt: date, task: task?.id, taskText: task?.text, goal: task?.goal,
                                                assets: summary.assets,
                                                origin: task?.origin, check: DeskOriginRules.check(task?.origin, column: .review, since: date),
                                                autoStarted: task?.autoStarted,
                                                agentID: task?.agentID, agentName: agentName(for: task?.agentID),
                                                lastUpdatedByAgentAt: task?.lastUpdatedByAgentAt, lastAgentNote: task?.lastAgentNote,
                                                suggestedDoneReason: task?.suggestedDoneReason,
                                                draftTitle: draftTitle),
                        replyID: summary.replyID ?? session.id)
    }

    /// What a finished reply made or points to, for the Review column: files and images it
    /// attached or names (that exist), then its web links. Newest reply only, at most six.
    static func assets(of reply: DisplayItem, folder: String?, limit: Int = 6) -> [Companion.DeskAsset] {
        var seen = Set<String>()
        var found: [Companion.DeskAsset] = []
        let fm = FileManager.default
        func addFile(_ path: String) {
            var directory: ObjCBool = false
            guard found.count < limit, seen.insert(path).inserted, fm.fileExists(atPath: path, isDirectory: &directory), !directory.boolValue else { return }
            let url = URL(fileURLWithPath: path)
            let image = MediaKind.isStillImage(path) || url.pathExtension.lowercased() == "gif"
            found.append(.init(kind: image ? "image" : "file", title: url.lastPathComponent, path: path))
        }
        reply.attachments?.forEach { addFile($0.url.path) }
        ChatSession.referencedImages(in: reply.text, folder: folder).forEach { addFile($0.path) }
        PathLinks.referencedFiles(in: reply.text, folder: folder).forEach(addFile)
        if let detector = Self.linkDetector {
            let text = reply.text
            for match in detector.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                guard found.count < limit, let url = match.url, ["http", "https"].contains(url.scheme ?? ""), seen.insert(url.absoluteString).inserted else { continue }
                let title = (url.host ?? url.absoluteString).replacingOccurrences(of: "www.", with: "") + (url.path.count > 1 ? url.path : "")
                found.append(.init(kind: "link", title: String(title.prefix(60)), url: url.absoluteString))
            }
        }
        return found
    }

    /// What a session waits on Shelby for, oldest first: its approvals, plans and questions,
    /// or else a recent reply that ends on a question. The Desk shows the first not silenced.
    private func waiting(in session: ChatSession, now: Date) -> [Waiting] {
        let place = placeName(session)
        let name = CompanionMapper.heading(session)
        func item(id: UUID, kind: String, text: String, questions: [Companion.Question]? = nil) -> Companion.DeskWaiting {
            .init(id: id, chatID: session.id, title: name.title, place: place, kind: kind, text: text, questions: questions, subtitle: name.subtitle)
        }
        let pending = session.pendingRequests
        if !pending.isEmpty {
            return pending.map { request in
                let date = request.timestamp ?? session.record.updatedAt
                if request.kind == .questions {
                    let questions = (request.questions ?? []).map { q in
                        Companion.Question(id: q.id, header: q.header, question: q.question,
                                           options: q.options.map { .init(label: $0.label, detail: $0.detail) },
                                           multiSelect: q.multiSelect, isSecret: q.isSecret)
                    }
                    var text = questions.first?.question ?? request.text
                    if questions.count > 1 { text += " (and \(questions.count - 1) more)" }
                    return Waiting(date: date, item: item(id: request.id, kind: "questions", text: Self.short(text), questions: questions), itemID: request.id)
                }
                let isPlan = request.approvalStyle == .plan
                let isScope = request.approvalStyle == .scope
                var waiting = item(id: request.id, kind: isPlan ? "plan" : isScope ? "scope" : "approval", text: Self.short(request.text))
                // The exact command or files, so it can be allowed from the Desk without opening it.
                if !isPlan, let detail = request.detail?.trimmingCharacters(in: .whitespacesAndNewlines), !detail.isEmpty {
                    waiting.detail = detail.count > 4000 ? String(detail.prefix(3999)) + "\u{2026}" : detail
                }
                return Waiting(date: date, item: waiting, itemID: request.id)
            }
        }
        // A draft has its own review card. Keep genuine pending requests above
        // actionable, without duplicating “Should I send it?” as a second card.
        if openTask(for: session.id)?.draftReview != nil { return [] }
        // A question in a reply: the last thing said is the agent's, asking. Sidequests and
        // automation runs report to their session, not to Shelby.
        // A work thread's reply between turns (background work still going) is progress.
        guard !session.isRunning, !session.isWorkPending, session.record.sidequestOf == nil, session.record.automationID == nil,
              now.timeIntervalSince(session.record.updatedAt) < Self.replyWindow else { return [] }
        let uStamp = Self.unloadedStamp(for: session)
        let lStamp = Self.loadedStamp(for: session)
        let extracted: ReplyWaitValue?
        if let cached = replyWaitCache[session.id], cached.key == uStamp,
           (lStamp == nil || cached.loaded == lStamp) {
            extracted = cached.result
        } else {
            session.ensureHistory()
            if let last = session.items.last(where: { $0.kind == .user || ($0.kind == .assistant && $0.phase == .final) }),
               last.kind == .assistant,
               let question = Self.question(in: last.text) {
                extracted = ReplyWaitValue(
                    date: last.timestamp ?? session.record.updatedAt,
                    question: question,
                    draftTitle: Self.draftSummary(in: last.text),
                    itemID: last.id
                )
            } else {
                extracted = nil
            }
            replyWaitCache[session.id] = (Self.unloadedStamp(for: session), Self.loadedStamp(for: session), extracted)
        }
        guard let extracted, now.timeIntervalSince(extracted.date) < Self.replyWindow else { return [] }
        var replyItem = item(id: session.id, kind: "reply", text: extracted.question)
        replyItem.draftTitle = extracted.draftTitle
        return [Waiting(date: extracted.date, item: replyItem, itemID: extracted.itemID)]
    }

    /// A session's Studio or project, or its parent's for a Sidechat, sidequest or work thread.
    func placeName(_ session: ChatSession, depth: Int = 0) -> String? {
        guard let model else { return nil }
        if let id = session.record.studioID, let studio = model.studio(id) { return studio.name }
        if let id = session.record.hubID, let hub = model.hub(id) { return hub.name }
        if session.record.projectFolder != nil { return session.projectName }
        if depth < 3, let parentID = session.record.sidechatOf ?? session.record.sidequestOf ?? session.record.workOf,
           let parent = model.sessions.first(where: { $0.id == parentID }) {
            return placeName(parent, depth: depth + 1)
        }
        return session.record.sidechatProjectFolder.map { ($0 as NSString).lastPathComponent }
    }

    /// Where a session is, as a place to propose: its Studio, its project (a worktree's or a
    /// Sidechat's, the project's own session), or loose.
    private func place(of session: ChatSession, depth: Int = 0) -> Companion.DeskPlace? {
        guard let model else { return nil }
        if let id = session.record.studioID, let studio = model.studio(id) {
            return Self.place(.init(id: studio.id, name: studio.name, instructions: studio.trimmedInstructions, kind: .studio))
        }
        if let id = session.record.hubID, let hub = model.hub(id) {
            return Self.place(.init(id: hub.id, name: hub.name, instructions: hub.trimmedSummary, kind: .hub))
        }
        let folder = session.record.worktreeOf ?? session.record.projectFolder
        if let folder, let project = model.sessions.first(where: { $0.record.projectFolder == folder && $0.record.worktreeOf == nil && $0.record.archivedAt == nil }) {
            return Self.place(.init(id: project.id, name: project.projectName,
                                    instructions: project.record.brief?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "", kind: .project))
        }
        if depth < 3, let parentID = session.record.sidechatOf ?? session.record.sidequestOf ?? session.record.workOf,
           let parent = model.sessions.first(where: { $0.id == parentID }) {
            return place(of: parent, depth: depth + 1)
        }
        return session.record.sidechatProjectFolder == nil ? Self.loose : nil
    }

    /// A place's own open sessions: a Studio's chats, a project's session with its Sidechats
    /// and worktrees, or loose ones. Never sidequests or automation runs.
    private func isAgentSession(_ session: ChatSession) -> Bool {
        session.record.agentID != nil || agents.contains(where: { $0.sessionID == session.id })
    }

    private func sessions(in place: Companion.DeskPlace) -> [ChatSession] {
        guard let model else { return [] }
        let agentSessions = Set(agents.map(\.sessionID))
        let open = model.sessions.filter {
            $0.record.archivedAt == nil && $0.record.sidequestOf == nil && $0.record.automationID == nil
                && $0.record.agentID == nil && !agentSessions.contains($0.id)
        }
        switch place.kind {
        case "studio":
            guard let id = place.id else { return [] }
            return open.filter { $0.record.studioID == id }
        case "hub":
            guard let id = place.id else { return [] }
            return open.filter { $0.record.hubID == id }
        case "project":
            guard let project = model.sessions.first(where: { $0.id == place.id }), let folder = project.record.projectFolder else { return [] }
            return open.filter { $0.id == project.id || $0.record.sidechatOf == project.id || $0.record.worktreeOf == folder }
        case "loose":
            return open.filter {
                $0.record.studioID == nil && $0.record.hubID == nil && $0.record.projectFolder == nil && $0.record.sidechatOf == nil && $0.record.sidechatProjectFolder == nil
            }
        default:
            return []
        }
    }

    private static func lastActive(_ session: ChatSession) -> Date { max(session.record.updatedAt, session.record.createdAt) }

    /// How much of what was said a session shares: words in its title count twice, then words
    /// in what it was first asked and what it last asked and said.
    static func overlap(_ said: Set<String>, with session: ChatSession) -> Int {
        let named = PlaceSuggestion.words(session.title)
        let text: String
        if !session.historyLoaded {
            text = [session.listSummary?.preview, session.listSummary?.reply].compactMap { $0 }.joined(separator: "\n")
        } else {
            let first = session.items.first { $0.kind == .user }
            let lastAsked = session.items.last { $0.kind == .user }
            let lastSaid = session.items.last { $0.kind == .assistant && $0.phase == .final }
            text = [first, lastAsked, lastSaid].compactMap { $0.map { String($0.text.prefix(2_000)) } }.joined(separator: "\n")
        }
        return named.intersection(said).count * 2 + PlaceSuggestion.words(text).subtracting(named).intersection(said).count
    }

    /// Open Studios, then projects' own sessions (not their Sidechats or worktrees), by name.
    private func choices() -> [PlaceSuggestion.Place] {
        guard let model else { return [] }
        func byName(_ a: PlaceSuggestion.Place, _ b: PlaceSuggestion.Place) -> Bool { a.name.localizedStandardCompare(b.name) == .orderedAscending }
        let studios = model.activeStudios.map {
            PlaceSuggestion.Place(id: $0.id, name: $0.name, instructions: $0.trimmedInstructions, kind: .studio)
        }
        let projects = model.sidebarProjects
            .filter { $0.record.sidechatOf == nil && $0.record.sidequestOf == nil && $0.record.worktreeOf == nil }
            .map { PlaceSuggestion.Place(id: $0.id, name: $0.projectName,
                                         instructions: $0.record.brief?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "", kind: .project) }
        let hubs = model.activeHubs.map {
            PlaceSuggestion.Place(id: $0.id, name: $0.name, instructions: $0.trimmedSummary, kind: .hub)
        }
        return studios.sorted(by: byName) + hubs.sorted(by: byName) + projects.sorted(by: byName)
    }

    private static func place(_ place: PlaceSuggestion.Place) -> Companion.DeskPlace {
        .init(kind: place.kind.rawValue, id: place.id, name: place.name,
              detail: place.instructions.isEmpty ? nil : short(place.instructions, limit: 500))
    }

    private static func desk(_ content: Content, revision: Int) -> Companion.Desk {
        .init(revision: revision, needsYou: content.needsYou, incoming: content.incoming, working: content.working, silenced: content.silenced,
              ready: content.ready, done: content.done, linked: content.linked, sourcePull: content.sourcePull, onHold: content.onHold,
              followed: content.followed, watch: watchState(), agents: content.agents)
    }

    /// The always-on Desk's status line, while it's on (not part of what counts as a change:
    /// its times move every minute).
    static func watchState(now: Date = Date()) -> Companion.DeskWatch? {
        guard AppPreferences.defaults.object(forKey: "deskAlwaysOn") as? Bool ?? false else { return nil }
        let points = DeskCheckpoints.load()
        let inbox = DeskInbox.shared
        let start = Calendar.current.startOfDay(for: now)
        let outbox = DeskOutbox.shared
        var next = Calendar.current.date(bySettingHour: DeskOutbox.digestHour, minute: DeskOutbox.digestMinute, second: 0, of: now)
        for _ in 0..<8 {
            guard let candidate = next else { break }
            if candidate > now || outbox.digestDue(now), !Calendar.current.isDateInWeekend(candidate) { break }
            next = Calendar.current.date(byAdding: .day, value: 1, to: candidate)
        }
        return .init(sources: [
            .init(name: "ClickUp", lastChecked: points.lastChecked["clickup"], problem: points.problems["clickup"]),
            .init(name: "Outlook", lastChecked: points.lastChecked["mail"], problem: points.problems["mail"]),
        ], pending: inbox.pending.count, running: inbox.isRunning, nextDigest: next,
           changesToday: inbox.events.filter { $0.receivedAt >= start }.count)
    }

    /// Now, in whole seconds, as desk.json keeps it.
    nonisolated private static func wholeSeconds() -> Date { Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down)) }

    // MARK: - Text

    /// A new session's name: the request's first line, short.
    static func title(_ text: String) -> String {
        let line = text.split(whereSeparator: \.isNewline).first.map { $0.trimmingCharacters(in: .whitespaces) } ?? text
        guard line.count > 48 else { return line }
        let cut = line.prefix(47)
        let end = cut.lastIndex(of: " ").map { cut[..<$0] } ?? cut
        return end.trimmingCharacters(in: .whitespaces.union(.punctuationCharacters)) + "\u{2026}"
    }

    /// The first message: the request, and the asker's note labelled as theirs.
    /// What an auto-started task's first message opens with: why it started, and to stop and
    /// ask at anything the rubric says needs Shelby.
    static func autoPreface(_ request: Companion.DeskRequest) -> String {
        let why = request.confidence.map { " (\($0.reason))" } ?? ""
        return "[Started automatically from the Desk: preparation was judged doable without the user\(why). Prepare a useful, reviewable result first. Final outbound approval is separate from preparation confidence: before sending, publishing, changing ClickUp or any other outbound action, stop and ask for approval. If a creative decision, missing information or access, or a permission blocks preparation itself, stop and ask instead of guessing. High confidence is not authorization to act outwardly.]\n\n"
    }

    static func message(_ request: Companion.DeskRequest) -> String {
        var extra: [String] = []
        if let goal = request.goal, !goal.isEmpty {
            extra.append("Goal (what we're aiming for together): \(goal)")
        }
        if let note = request.note, !note.isEmpty {
            let who = ["you": "Shelby", "claude": "Claude", "codex": "Codex"][request.source] ?? request.source.capitalized
            extra.append("Note from \(who) with this request: \(note)")
        }
        guard !extra.isEmpty else { return request.text }
        return request.text + "\n\n---\n" + extra.joined(separator: "\n")
    }

    /// The question a reply ends on ("Want me to ship it?"), if it ends on one.
    static func question(in markdown: String) -> String? {
        // A long reply's end is enough; code blocks aren't questions to Shelby.
        let text = String(markdown.suffix(4_000)).replacingOccurrences(of: #"```[\s\S]*?(```|$)"#, with: " ", options: .regularExpression)
        guard var line = text.split(whereSeparator: \.isNewline).map({ $0.trimmingCharacters(in: .whitespaces) }).last(where: { !$0.isEmpty }) else { return nil }
        line = line.replacingOccurrences(of: #"^([-*+>]|\d+[.)])\s+"#, with: "", options: .regularExpression)
        for mark in ["**", "__", "`", "*"] { line = line.replacingOccurrences(of: mark, with: "") }
        line = line.trimmingCharacters(in: CharacterSet(charactersIn: " _)\"'\u{201D}\u{2019}"))
        guard line.hasSuffix("?") else { return nil }
        // Just the question: its line's last sentence.
        var start = line.startIndex
        var index = line.startIndex
        while index < line.index(before: line.endIndex) {
            let next = line.index(after: index)
            if ".!?".contains(line[index]), line[next] == " " { start = next }
            index = next
        }
        let question = line[start...].trimmingCharacters(in: .whitespaces)
        return question.count > 1 ? short(question) : nil
    }

    static func short(_ text: String, limit: Int = 240) -> String {
        let flat = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return flat.count > limit ? String(flat.prefix(limit - 1)).trimmingCharacters(in: .whitespaces) + "\u{2026}" : flat
    }

    private static func identityText(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ").lowercased()
    }

    private static func clean(_ text: String?) -> String? {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }

    private static func requestID(_ body: JSON) throws -> UUID {
        guard let id = body["id"]?.string.flatMap(UUID.init(uuidString:)) else { throw Failure(status: 404, message: "That request is gone.") }
        return id
    }

    // MARK: - Saving

    /// The tasks or silences changed: saved now, and announced.
    private func changed() {
        if ingesting { return }
        revision += 1
        let content = current()
        shown = content
        save()
        onChange?(Self.desk(content, revision: revision))
    }

    /// A change only sessions made: the revision is saved soon, so it never goes back after a restart.
    private func scheduleSave() {
        guard !saveScheduled else { return }
        saveScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.saveScheduled = false
                self.save()
            }
        }
    }

    private func save() {
        do {
            try persist()
        } catch {
            RuntimeHooks.note("The Desk couldn't save: \(error.localizedDescription)")
        }
    }

    private func persist() throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let savedAgents = agents.map { item -> Companion.DeskAgent in
            var copy = item
            copy.isRunning = nil
            copy.automationCount = nil
            copy.instructions = nil
            copy.avatarUpdatedAt = nil
            copy.quickSkillName = nil
            if var watchers = copy.watchers {
                for i in watchers.indices {
                    watchers[i].lastCheckedAt = nil
                    watchers[i].lastTriggeredAt = nil
                    watchers[i].lastProblem = nil
                }
                copy.watchers = watchers.isEmpty ? nil : watchers
            }
            return copy
        }
        try Companion.encoder.encode(Saved(revision: revision, requests: requests, silences: silences, tasks: tasks, sourceChecks: sourceChecks,
                                           followed: followed.sorted { $0.uuidString < $1.uuidString },
                                           agents: savedAgents.isEmpty ? nil : savedAgents)).write(to: file, options: .atomic)
    }

    // MARK: - Desk Agents

    func agent(id: UUID) -> Companion.DeskAgent? {
        agents.first { $0.id == id }
    }

    func agent(forSession sessionID: UUID) -> Companion.DeskAgent? {
        agents.first { $0.sessionID == sessionID }
    }

    private func agentName(for id: UUID?) -> String? {
        id.flatMap { aid in agents.first { $0.id == aid }?.name }
    }

    private func request(for task: TaskRecord) -> Companion.DeskRequest {
        task.request(agentName: agentName(for: task.agentID))
    }

    private func liveAgents(byID: [UUID: ChatSession]) -> [Companion.DeskAgent] {
        let routines = ProjectAutomations.routines(in: ProjectAutomations.load())
        let watcherPoints = AgentWatcherCheckpoints.load()
        return agents.map { deskAgent in
            var copy = deskAgent
            let owned = routines.filter { $0.first?.agentID == deskAgent.id }
            copy.automationCount = owned.count
            let sessionRunning = byID[deskAgent.sessionID]?.isRunning ?? false
            let runRunning = byID.values.contains {
                $0.record.archivedAt == nil && $0.record.agentID == deskAgent.id && $0.record.automationID != nil
                    && ($0.isRunning || $0.record.pressureHold != nil)
            }
            copy.isRunning = sessionRunning || runRunning
            let memory = DeskMemory.forAgent(deskAgent.id)
            let text = memory.read("instructions.md").trimmingCharacters(in: .whitespacesAndNewlines)
            copy.instructions = text.isEmpty ? nil : text
            copy.avatarUpdatedAt = memory.avatarUpdatedAt
            if let qid = deskAgent.quickSkillID, !qid.isEmpty {
                copy.quickSkillName = SkillCatalog.entry(id: qid)?.name ?? SkillCatalog.humanizeSlug(qid)
            } else {
                copy.quickSkillName = nil
            }
            if var watchers = copy.watchers {
                for i in watchers.indices {
                    let st = watcherPoints.watchers[watchers[i].id.uuidString]
                    watchers[i].lastCheckedAt = st?.lastCheckedAt
                    watchers[i].lastTriggeredAt = st?.lastTriggeredAt
                    watchers[i].lastProblem = st?.lastProblem
                }
                copy.watchers = watchers
            }
            return copy
        }
    }

    func watchersChanged() {
        changed()
    }

    private static func sanitizeWatchers(_ raw: [Companion.DeskAgentWatcher]?) -> [Companion.DeskAgentWatcher]? {
        guard let raw else { return nil }
        let cleaned = raw.map { item -> Companion.DeskAgentWatcher in
            var w = item
            if !["agentBrowserEmail", "appleMail", "assignedThreads", "clickup"].contains(w.kind) {
                w.kind = "agentBrowserEmail"
            }
            let name = w.name.trimmingCharacters(in: .whitespacesAndNewlines)
            w.name = name.isEmpty ? (w.kind == "assignedThreads" ? "Assigned Threads" : "Email Watcher") : name
            if !["askInChat", "quietTriage"].contains(w.mode) {
                w.mode = "askInChat"
            }
            w.url = w.url.trimmingCharacters(in: .whitespacesAndNewlines)
            w.account = w.account.trimmingCharacters(in: .whitespacesAndNewlines)
            w.intervalMinutes = min(1440, max(1, w.intervalMinutes))
            w.vipSenders = w.vipSenders.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            w.ignoreSenders = w.ignoreSenders.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            w.includeKeywords = w.includeKeywords.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            w.filterPrompt = w.filterPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
            w.lastCheckedAt = nil
            w.lastTriggeredAt = nil
            w.lastProblem = nil
            return w
        }
        return cleaned.isEmpty ? nil : cleaned
    }
    /// A host-local handoff, never part of workspace sync. Only the running
    /// daemon writes Desk state. Stage the destination after the source receipt.
    struct MailHandoff: Codable {
        let agentID: UUID
        let watcherID: UUID
        let studio: Bool
        let watcher: Companion.DeskAgentWatcher?
    }

    func applyMailHandoff(_ request: MailHandoff, studio: Bool) throws {
        guard request.studio == studio, let index = agents.firstIndex(where: { $0.id == request.agentID }) else {
            throw RuntimeFailure("Mail handoff belongs to a different host or agent.")
        }
        let previous = agents[index].watchers
        var watchers = previous ?? []
        if studio {
            guard let watcher = request.watcher, watcher.id == request.watcherID,
                  watcher.kind == "agentBrowserEmail", watcher.includeSent == true,
                  AgentBrowserEmailScraper.sentURL(watcher.url) != nil,
                  agents[index].enabled else { throw RuntimeFailure("Invalid Outlook handoff.") }
            if watchers.contains(where: { $0.id == watcher.id && $0.kind == watcher.kind && $0.url == watcher.url && $0.includeSent == true }) { return }
            guard !watchers.contains(where: { $0.kind == watcher.kind }),
                  !agents.contains(where: { $0.watchers?.contains(where: { $0.id == watcher.id }) == true }) else {
                throw RuntimeFailure("An existing watcher would be duplicated.")
            }
            watchers.append(watcher)
        } else {
            guard request.watcher == nil else { throw RuntimeFailure("Invalid source handoff.") }
            guard let i = watchers.firstIndex(where: { $0.id == request.watcherID }) else {
                throw RuntimeFailure("Source watcher not found.")
            }
            guard watchers[i].kind == "agentBrowserEmail" else { throw RuntimeFailure("Only mail monitoring can move.") }
            watchers.remove(at: i)
        }
        agents[index].watchers = watchers.isEmpty ? nil : watchers
        revision += 1
        do { try persist() }
        catch { agents[index].watchers = previous; revision -= 1; throw error }
    }

    /// When Mac Studio is the single Desk host (`studioOwnsDesk == true`), Studio runs every
    /// enabled agent and watcher automatically while MacBook stays idle (no duplicate runs).
    /// When `studioOwnsDesk == false` (single-Mac or legacy mail-handoff tests), falls back to
    /// the original host-local / explicit-mailbox behavior.
    func automaticWatcherAgents(studio: Bool, assignment: MailHandoff?, studioOwnsDesk: Bool = false) -> [Companion.DeskAgent] {
        if studioOwnsDesk {
            return studio ? agents : []
        }
        guard studio else { return agents }
        guard let assignment, assignment.studio, var agent = agent(id: assignment.agentID),
              let mailbox = agent.watchers?.first(where: {
                  $0.id == assignment.watcherID && $0.kind == "agentBrowserEmail" &&
                  AgentBrowserEmailScraper.sentURL($0.url) != nil
              }) else { return [] }
        agent.watchers = [mailbox]
        return [agent]
    }

    func prepareMailHandoff(studio: Bool) throws -> MailHandoff? {
        let folder = file.deletingLastPathComponent().appendingPathComponent("Desk")
        let pending = folder.appendingPathComponent("outlook-handoff.json")
        let receipt = folder.appendingPathComponent("outlook-host.json")
        let fm = FileManager.default
        if fm.fileExists(atPath: pending.path) {
            let data = try Data(contentsOf: pending)
            let request = try Companion.decoder.decode(MailHandoff.self, from: data)
            try applyMailHandoff(request, studio: studio)
            let done = MailHandoff(agentID: request.agentID, watcherID: request.watcherID, studio: studio, watcher: nil)
            try Companion.encoder.encode(done).write(to: receipt, options: .atomic)
            try fm.removeItem(at: pending)
        }
        guard fm.fileExists(atPath: receipt.path) else { return nil }
        return try Companion.decoder.decode(MailHandoff.self, from: Data(contentsOf: receipt))
    }


    func checkAgentWatchers(_ id: UUID, watcherID: UUID? = nil) throws {
        guard let deskAgent = agents.first(where: { $0.id == id }) else {
            throw Failure(status: 404, message: "That Agent is gone.")
        }
        guard !(deskAgent.watchers ?? []).isEmpty else {
            throw Failure(status: 400, message: "\(deskAgent.name) has no watchers configured yet.")
        }
        #if CHATTERBOX_HEADLESS
        AgentWatcherEngine.shared.checkNow(agentID: id, watcherID: watcherID)
        #else
        _ = watcherID
        throw Failure(status: 503, message: "Agent watchers run in Chatterbox's background service.")
        #endif
    }

    /// Normalizes a multi-scope list, resolving Studio names and Project folder paths from the live model.
    /// Resolves a `"hub"` DeskAgentScope to its live Hub record.
    private func hubForScope(_ scope: Companion.DeskAgentScope) -> Hub? {
        guard scope.kind == "hub" else { return nil }
        let catalog = model?.activeHubs ?? (Hubs.lookup?() ?? Hubs.load()).filter { $0.archivedAt == nil }
        if let id = scope.scopeID.flatMap(UUID.init(uuidString:)),
           let match = catalog.first(where: { $0.id == id }) {
            return match
        }
        if !scope.label.isEmpty,
           let match = catalog.first(where: { $0.name.caseInsensitiveCompare(scope.label) == .orderedSame }) {
            return match
        }
        return nil
    }

    /// Returns the Hub root folder for a Hub-scoped Agent (so its memory lives at `<hub>/agent/`).
    func hubFolder(forAgent id: UUID) -> String? {
        guard let agent = agents.first(where: { $0.id == id }) else { return nil }
        for scope in agent.effectiveScopes where scope.kind == "hub" {
            if let hub = hubForScope(scope) { return hub.folder }
        }
        return nil
    }

    private func sanitizeScopes(_ raw: [Companion.DeskAgentScope]) -> [Companion.DeskAgentScope] {
        var out: [Companion.DeskAgentScope] = []
        var seen = Set<String>()
        for item in raw {
            let kind = item.kind.lowercased()
            guard kind == "hub" || kind == "studio" || kind == "project" else { continue }
            var scopeID = Self.clean(item.scopeID)
            var label = Self.clean(item.label) ?? ""
            if kind == "hub" {
                let catalog = model?.activeHubs ?? (Hubs.lookup?() ?? Hubs.load()).filter { $0.archivedAt == nil }
                if let hid = scopeID.flatMap(UUID.init(uuidString:)), let hub = catalog.first(where: { $0.id == hid }) {
                    scopeID = hub.id.uuidString
                    label = hub.name
                } else if scopeID == nil, !label.isEmpty,
                          let hub = catalog.first(where: { $0.name.caseInsensitiveCompare(label) == .orderedSame }) {
                    scopeID = hub.id.uuidString
                    label = hub.name
                }
            } else if kind == "studio" {
                if let sid = scopeID.flatMap(UUID.init(uuidString:)), let studio = model?.studio(sid) {
                    label = studio.name
                } else if scopeID == nil, !label.isEmpty,
                          let studio = model?.activeStudios.first(where: { $0.name.caseInsensitiveCompare(label) == .orderedSame }) {
                    scopeID = studio.id.uuidString
                    label = studio.name
                }
            } else if kind == "project" {
                if let rawID = scopeID {
                    if let session = model?.sidebarProjects.first(where: {
                        $0.record.projectFolder == rawID || $0.id.uuidString == rawID
                    }) {
                        scopeID = session.record.projectFolder ?? rawID
                        if label.isEmpty { label = session.projectName }
                    } else if label.isEmpty, rawID.hasPrefix("/") {
                        label = URL(fileURLWithPath: rawID).lastPathComponent
                    }
                } else if !label.isEmpty,
                          let session = model?.sidebarProjects.first(where: { $0.projectName.caseInsensitiveCompare(label) == .orderedSame }) {
                    scopeID = session.record.projectFolder
                    label = session.projectName
                }
            }
            guard !label.isEmpty || scopeID != nil else { continue }
            let finalLabel = label.isEmpty ? (scopeID ?? kind.capitalized) : label
            let normalized = Companion.DeskAgentScope(kind: kind, scopeID: scopeID, label: finalLabel)
            let dedupKey = "\(kind):\(scopeID?.lowercased() ?? finalLabel.lowercased())"
            if seen.insert(dedupKey).inserted {
                out.append(normalized)
            }
        }
        return out
    }

    /// Maps an Agent's primary scope to its matching DeskPlace when creating cards without `--place`.
    private func placeForAgent(_ deskAgent: Companion.DeskAgent, among choices: [PlaceSuggestion.Place]) -> Companion.DeskPlace? {
        guard let primary = deskAgent.primaryScope else { return nil }
        switch primary.kind {
        case "studio":
            if let id = primary.scopeID.flatMap(UUID.init(uuidString:)),
               let match = choices.first(where: { $0.kind == .studio && $0.id == id }) {
                return Self.place(match)
            }
            if let match = choices.first(where: { $0.kind == .studio && $0.name.caseInsensitiveCompare(primary.label) == .orderedSame }) {
                return Self.place(match)
            }
            return nil
        case "project":
            if let folder = primary.scopeID, let model,
               let session = model.sidebarProjects.first(where: { $0.record.projectFolder == folder }),
               let match = choices.first(where: { $0.kind == .project && $0.id == session.id }) {
                return Self.place(match)
            }
            if let match = choices.first(where: { $0.kind == .project && $0.name.caseInsensitiveCompare(primary.label) == .orderedSame }) {
                return Self.place(match)
            }
            return nil
        default:
            return nil
        }
    }

    private func taskMatchesScopeName(_ task: TaskRecord, name: String) -> Bool {
        let needle = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return true }
        if needle.caseInsensitiveCompare("general") == .orderedSame || needle.caseInsensitiveCompare("untagged") == .orderedSame {
            return taskPlaceName(task) == nil
        }
        return taskPlaceName(task)?.caseInsensitiveCompare(needle) == .orderedSame
    }

    private func taskPlaceName(_ task: TaskRecord) -> String? {
        if let chatID = task.chatID, let session = model?.sessions.first(where: { $0.id == chatID }) {
            return placeName(session) ?? task.proposed?.name
        }
        return task.proposed?.name
    }

    /// Compact summary of a Chatterbox session in an Agent's scope (active or recently archived)
    /// so the Agent can keep `projects.md` current and delegate new data to the right thread.
    struct ScopeThread: Codable, Equatable {
        var id: UUID
        var title: String
        var place: String?
        var archived: Bool
        var running: Bool
        var waitingOnYou: Bool
        var taskID: UUID?
        var updatedAt: Date
    }

    /// Whether `session` belongs to any of `agent`'s assigned scopes (excluding the Agent's own
    /// chat and ephemeral automation sidequests).
    /// A child can inherit a Hub link even when its own record predates Hub IDs.
    private func linkedToHub(_ session: ChatSession, hub: Hub, agent: Companion.DeskAgent) -> Bool {
        var pending = [session], visited = Set<UUID>()
        let root = URL(fileURLWithPath: hub.folder).resolvingSymlinksInPath().standardizedFileURL.path
        while let item = pending.popLast() {
            guard visited.insert(item.id).inserted else { continue }
            if item.id == agent.sessionID { return true }
            let r = item.record
            if r.agentID != nil || r.automationID != nil { continue }
            if let id = r.hubID {
                if id == hub.id { return true }
                continue
            }
            if hub.kind == .vertical && root != "/" {
                for path in [r.sidechatFolder, r.studioWorkingFolder, r.projectFolder, r.sidechatProjectFolder, r.hubFolder].compactMap({ $0 }) where path.hasPrefix("/") {
                    let location = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
                    if location == root || location.hasPrefix(root + "/") { return true }
                }
            }
            for id in [r.workOf, r.sidechatOf, r.sidequestOf].compactMap({ $0 }) {
                if let parent = model?.sessions.first(where: { $0.id == id }) { pending.append(parent) }
            }
        }
        return false
    }

    private static let linkDetector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    func sessionMatchesAgent(_ session: ChatSession, agent deskAgent: Companion.DeskAgent, tagRegistry: ContextTagRegistry? = nil) -> Bool {
        guard session.id != deskAgent.sessionID,
              session.record.automationID == nil,
              session.record.agentID == nil else { return false }
        if deskAgent.isGeneralScope { return true }
        // A thread carrying any Desk task in this Agent's scope always counts as in-scope.
        let tags = tagRegistry ?? ContextTags.load()
        if tasks.contains(where: { $0.chatID == session.id && taskMatchesAgent($0, agent: deskAgent, tagRegistry: tags) }) {
            return true
        }
        let pName = placeName(session)
        for scope in deskAgent.effectiveScopes {
            switch scope.kind {
            case "hub":
                if let hub = hubForScope(scope) {
                    if linkedToHub(session, hub: hub, agent: deskAgent) { return true }
                    let sessionStudio = session.record.studioID.flatMap { model?.studio($0) }
                    let sessionProject: String? = {
                        if let pf = session.record.projectFolder { return pf }
                        if let frontID = session.record.workOf,
                           let front = model?.sessions.first(where: { $0.id == frontID }) {
                            return front.record.projectFolder
                        }
                        return nil
                    }()
                    if hub.matches(studio: sessionStudio, projectFolder: sessionProject, tagRegistry: tags) {
                        return true
                    }
                }
            case "studio":
                if let studioID = scope.scopeID.flatMap(UUID.init(uuidString:)),
                   session.record.studioID == studioID { return true }
                if pName?.caseInsensitiveCompare(scope.label) == .orderedSame { return true }
            case "project":
                if let folder = scope.scopeID {
                    if session.record.projectFolder == folder { return true }
                    if let frontID = session.record.workOf,
                       let front = model?.sessions.first(where: { $0.id == frontID }),
                       front.record.projectFolder == folder { return true }
                }
                if pName?.caseInsensitiveCompare(scope.label) == .orderedSame { return true }
            default:
                continue
            }
        }
        return false
    }

    /// Live sessions belonging to `agent`'s scope (excluding sub-threads like sidequests and
    /// work threads, which already report back to their parent thread), with place and Desk task ID.
    func matchingSessions(for deskAgent: Companion.DeskAgent, archivedLimit: Int = 40) -> [(session: ChatSession, place: String?, taskID: UUID?)] {
        guard let model else { return [] }
        let tags = ContextTags.load()
        var taskByChat: [UUID: UUID] = [:]
        for task in tasks {
            if let chat = task.chatID, taskByChat[chat] == nil { taskByChat[chat] = task.id }
        }
        let matching = model.sessions.filter {
            $0.record.sidequestOf == nil && $0.record.workOf == nil && sessionMatchesAgent($0, agent: deskAgent, tagRegistry: tags)
        }.sorted { $0.record.updatedAt > $1.record.updatedAt }
        let active = matching.filter { $0.record.archivedAt == nil }
        let archived = matching.filter { $0.record.archivedAt != nil }.prefix(archivedLimit)
        return (active + archived).map { ($0, placeName($0), taskByChat[$0.id]) }
    }

    /// Active threads plus up to 40 recently archived threads in `agent`'s scope, newest first.
    func scopeThreads(for deskAgent: Companion.DeskAgent, archivedLimit: Int = 40) -> [ScopeThread] {
        guard let model else { return [] }
        let tags = ContextTags.load()
        var taskByChat: [UUID: UUID] = [:]
        for task in tasks {
            if let chat = task.chatID, taskByChat[chat] == nil { taskByChat[chat] = task.id }
        }
        let matching = model.sessions.filter { sessionMatchesAgent($0, agent: deskAgent, tagRegistry: tags) }
            .sorted { $0.record.updatedAt > $1.record.updatedAt }
        let active = matching.filter { $0.record.archivedAt == nil }
        let archived = matching.filter { $0.record.archivedAt != nil }.prefix(archivedLimit)
        return (active + archived).map { session in
            ScopeThread(
                id: session.id,
                title: session.title,
                place: placeName(session),
                archived: session.record.archivedAt != nil,
                running: session.isRunning,
                waitingOnYou: session.isWaitingOnYou,
                taskID: taskByChat[session.id],
                updatedAt: session.record.updatedAt
            )
        }
    }

    /// Validates an Agent's `tell` delegation against its scope and returns the Agent's
    /// persistent name + chat ID so delegated messages show the Agent's name and replies
    /// reach its live chat instead of an ephemeral archived automation run.
    func prepareAgentDelegation(agentID: UUID, to target: ChatSession) throws -> (name: String, sessionID: UUID)? {
        guard let deskAgent = agents.first(where: { $0.id == agentID }) else { return nil }
        guard target.id != deskAgent.sessionID else {
            throw Failure(status: 400, message: "Can't delegate to \(deskAgent.name)'s own chat.")
        }
        guard target.record.automationID == nil else {
            throw Failure(status: 400, message: "Can't delegate to an automation run.")
        }
        guard sessionMatchesAgent(target, agent: deskAgent) else {
            throw Failure(status: 403, message: "\(deskAgent.name) can only delegate messages to threads in \(deskAgent.scopeLabel).")
        }
        agentRunDelegations[deskAgent.id, default: 0] += 1
        return (name: deskAgent.name, sessionID: deskAgent.sessionID)
    }

    /// Whether `task` falls within any of `agent`'s assigned scopes. General agents see everything.
    func taskMatchesAgent(_ task: TaskRecord, agent deskAgent: Companion.DeskAgent, tagRegistry: ContextTagRegistry? = nil) -> Bool {
        if deskAgent.isGeneralScope { return true }
        if task.agentID == deskAgent.id { return true }
        let pName = taskPlaceName(task)
        let linkedSession = task.chatID.flatMap { cid in model?.sessions.first(where: { $0.id == cid }) }
        var loadedRegistry = tagRegistry
        for scope in deskAgent.effectiveScopes {
            switch scope.kind {
            case "hub":
                if let hub = hubForScope(scope) {
                    if task.proposed?.kind == "hub", task.proposed?.id == hub.id { return true }
                    if let linkedSession, linkedToHub(linkedSession,hub:hub,agent:deskAgent) { return true }
                    let registry = loadedRegistry ?? {
                        let loaded = ContextTags.load()
                        loadedRegistry = loaded
                        return loaded
                    }()
                    if let studioID = linkedSession?.record.studioID ?? (task.proposed?.kind == "studio" ? task.proposed?.id : nil),
                       let studio = model?.studio(studioID),
                       hub.matches(studio: studio, projectFolder: nil, tagRegistry: registry) {
                        return true
                    }
                    let projFolder: String? = {
                        if let pf = linkedSession?.record.projectFolder { return pf }
                        if task.proposed?.kind == "project", let pid = task.proposed?.id,
                           let proj = model?.sidebarProjects.first(where: { $0.id == pid }) {
                            return proj.record.projectFolder
                        }
                        return nil
                    }()
                    if let projFolder, hub.matches(studio: nil, projectFolder: projFolder, tagRegistry: registry) {
                        return true
                    }
                }
            case "studio":
                if let studioID = scope.scopeID.flatMap(UUID.init(uuidString:)) {
                    if task.proposed?.kind == "studio", task.proposed?.id == studioID { return true }
                    if linkedSession?.record.studioID == studioID { return true }
                }
                if pName?.caseInsensitiveCompare(scope.label) == .orderedSame { return true }
            case "project":
                if let folder = scope.scopeID {
                    if linkedSession?.record.projectFolder == folder { return true }
                    if let model,
                       let project = model.sidebarProjects.first(where: { $0.record.projectFolder == folder }),
                       task.proposed?.kind == "project", task.proposed?.id == project.id { return true }
                }
                if pName?.caseInsensitiveCompare(scope.label) == .orderedSame { return true }
            default:
                continue
            }
        }
        return false
    }

    private func assertInScope(place: Companion.DeskPlace?, agent deskAgent: Companion.DeskAgent) throws {
        guard !deskAgent.isGeneralScope else { return }
        guard let place else { return }
        for scope in deskAgent.effectiveScopes {
            if scope.kind == "hub", let hub = hubForScope(scope) {
                if place.kind == "hub", place.id == hub.id { return }
                let registry = ContextTags.load()
                if place.kind == "studio", let sid = place.id, let studio = model?.studio(sid),
                   hub.matches(studio: studio, projectFolder: nil, tagRegistry: registry) { return }
                if place.kind == "project", let pid = place.id,
                   let project = model?.sidebarProjects.first(where: { $0.id == pid }),
                   let folder = project.record.projectFolder,
                   hub.matches(studio: nil, projectFolder: folder, tagRegistry: registry) { return }
                if place.name.caseInsensitiveCompare(hub.name) == .orderedSame { return }
            } else if scope.kind == "studio" {
                if let studioID = scope.scopeID.flatMap(UUID.init(uuidString:)), place.kind == "studio", place.id == studioID { return }
                if place.name.caseInsensitiveCompare(scope.label) == .orderedSame { return }
            } else if scope.kind == "project" {
                if let folder = scope.scopeID, let model,
                   let project = model.sidebarProjects.first(where: { $0.record.projectFolder == folder }),
                   place.kind == "project", place.id == project.id { return }
                if place.name.caseInsensitiveCompare(scope.label) == .orderedSame { return }
            }
        }
        throw Failure(status: 403, message: "\(deskAgent.name) can only manage cards in \(deskAgent.allScopesLabel).")
    }

    private func assertInScope(task: TaskRecord, agent deskAgent: Companion.DeskAgent) throws {
        guard taskMatchesAgent(task, agent: deskAgent) else {
            throw Failure(status: 403, message: "\(deskAgent.name) can only update cards in \(deskAgent.allScopesLabel).")
        }
    }

    @discardableResult
    func createAgent(_ request: Companion.DeskAgentCreateRequest) throws -> Companion.DeskAgent {
        let name = request.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw Failure(status: 400, message: "Name the Agent.") }

        let kind: String
        let scopeID: String?
        let label: String
        let resolvedScopes: [Companion.DeskAgentScope]?
        if let rawScopes = request.scopes {
            let cleaned = sanitizeScopes(rawScopes)
            if let primary = cleaned.first {
                kind = primary.kind
                scopeID = primary.scopeID
                label = cleaned.count == 1 ? primary.label : cleaned.map(\.label).joined(separator: ", ")
                resolvedScopes = cleaned
            } else {
                kind = "general"
                scopeID = nil
                label = "General"
                resolvedScopes = nil
            }
        } else {
            let rawKind = request.scopeKind.lowercased()
            guard ["hub", "studio", "project", "general"].contains(rawKind) else {
                throw Failure(status: 400, message: "Scope must be hub, studio, project, or general.")
            }
            if rawKind == "general" {
                kind = "general"
                scopeID = nil
                label = "General"
                resolvedScopes = nil
            } else {
                let cleaned = sanitizeScopes([Companion.DeskAgentScope(kind: rawKind, scopeID: Self.clean(request.scopeID), label: Self.clean(request.scopeLabel) ?? "")])
                if let primary = cleaned.first {
                    kind = primary.kind
                    scopeID = primary.scopeID
                    label = primary.label
                    resolvedScopes = cleaned
                } else {
                    kind = rawKind
                    scopeID = Self.clean(request.scopeID)
                    label = Self.clean(request.scopeLabel) ?? name
                    resolvedScopes = [Companion.DeskAgentScope(kind: kind, scopeID: scopeID, label: label)]
                }
            }
        }

        let id = UUID()
        let sessionID: UUID
        if let existing = request.existingSessionID, let session = model?.sessions.first(where: { $0.id == existing }) {
            session.record.agentID = id
            if session.record.archivedAt != nil { session.setArchived(false) }
            session.onChange?(session)
            sessionID = session.id
        } else if let model {
            let preferredBackend = request.backend.flatMap(Backend.init(rawValue:))
            let session: ChatSession
            if kind == "hub", let hid = scopeID.flatMap(UUID.init(uuidString:)),
               let hub = (model.activeHubs.first(where: { $0.id == hid }) ?? (Hubs.lookup?() ?? Hubs.load()).first(where: { $0.id == hid })) {
                #if CHATTERBOX_HEADLESS
                session = try model.newChat(in: hub, backend: preferredBackend)
                #else
                session = model.newChat(in: hub, backend: preferredBackend)
                #endif
            } else if kind == "studio", let sid = scopeID.flatMap(UUID.init(uuidString:)), let studio = model.studio(sid) {
                #if CHATTERBOX_HEADLESS
                session = try model.newChat(in: studio, backend: preferredBackend)
                #else
                session = model.newChat(in: studio, backend: preferredBackend)
                #endif
            } else {
                #if CHATTERBOX_HEADLESS
                session = try model.newChat(backend: preferredBackend)
                #else
                session = model.newChat(backend: preferredBackend)
                #endif
            }
            session.record.title = name
            session.record.agentID = id
            if let m = Self.clean(request.model) {
                switch session.record.backend {
                case .claude: session.setModel(m)
                case .codex: session.setCodexModel(m)
                case .gemini: session.setGeminiModel(m)
                }
            }
            if let e = Self.clean(request.effort) {
                switch session.record.backend {
                case .claude: session.setEffort(e)
                case .codex: session.setCodexEffort(e)
                case .gemini: session.setGeminiEffort(e)
                }
            }
            session.onChange?(session)
            sessionID = session.id
        } else {
            sessionID = request.existingSessionID ?? UUID()
        }
        let created = Companion.DeskAgent(
            id: id, name: name, scopeKind: kind, scopeID: scopeID, scopeLabel: label,
            scopes: resolvedScopes,
            sessionID: sessionID, backend: Self.clean(request.backend), model: Self.clean(request.model),
            effort: Self.clean(request.effort), enabled: true, createdAt: Self.wholeSeconds(),
            watchers: Self.sanitizeWatchers(request.watchers)
        )
        agents.append(created)
        if let hubDir = hubFolder(forAgent: id) {
            DeskMemory.migrateToHubIfNeeded(agentID: id, hubFolder: hubDir)
        }
        let memory = DeskMemory.forAgent(id)
        memory.ensure(agentName: name, scopeLabel: label, initialInstructions: request.instructions)
        changed()
        return created
    }

    func updateAgent(_ id: UUID, _ request: Companion.DeskAgentUpdateRequest) throws {
        guard let index = agents.firstIndex(where: { $0.id == id }) else {
            throw Failure(status: 404, message: "That Agent is gone.")
        }
        if let name = Self.clean(request.name) {
            agents[index].name = name
            if let session = model?.sessions.first(where: { $0.id == agents[index].sessionID }) {
                session.record.title = name
                session.onChange?(session)
            }
            var all = ProjectAutomations.load()
            var updatedAutomations = false
            for i in all.indices where all[i].agentID == id {
                all[i].reportSessionTitle = name
                updatedAutomations = true
            }
            if updatedAutomations {
                try? ProjectAutomations.save(all)
                model?.automationsChanged()
            }
        }
        if let rawScopes = request.scopes {
            let cleaned = sanitizeScopes(rawScopes)
            if let primary = cleaned.first {
                agents[index].scopeKind = primary.kind
                agents[index].scopeID = primary.scopeID
                agents[index].scopeLabel = cleaned.count == 1 ? primary.label : cleaned.map(\.label).joined(separator: ", ")
                agents[index].scopes = cleaned
            } else {
                agents[index].scopeKind = "general"
                agents[index].scopeID = nil
                agents[index].scopeLabel = "General"
                agents[index].scopes = nil
            }
        } else if request.scopeKind != nil || request.scopeID != nil || request.scopeLabel != nil {
            if let kind = request.scopeKind?.lowercased(), ["hub", "studio", "project", "general"].contains(kind) {
                agents[index].scopeKind = kind
            }
            if let scopeID = request.scopeID { agents[index].scopeID = Self.clean(scopeID) }
            if let label = Self.clean(request.scopeLabel) { agents[index].scopeLabel = label }
            if agents[index].scopeKind == "general" {
                agents[index].scopeID = nil
                agents[index].scopeLabel = "General"
                agents[index].scopes = nil
            } else {
                let cleaned = sanitizeScopes([Companion.DeskAgentScope(kind: agents[index].scopeKind, scopeID: agents[index].scopeID, label: agents[index].scopeLabel)])
                agents[index].scopes = cleaned.isEmpty ? nil : cleaned
                if let primary = cleaned.first {
                    agents[index].scopeID = primary.scopeID
                    agents[index].scopeLabel = primary.label
                }
            }
        }
        // If this Agent is now Hub-scoped, migrate its memory into `<hub>/agent/` and align its
        // chat session cwd to the Hub root (when not actively running).
        if let hubDir = hubFolder(forAgent: id) {
            DeskMemory.migrateToHubIfNeeded(agentID: id, hubFolder: hubDir)
            DeskMemory.forAgent(id).ensure(agentName: agents[index].name, scopeLabel: agents[index].scopeLabel)
            if let primary = agents[index].primaryScope, primary.kind == "hub",
               let hub = hubForScope(primary),
               let session = model?.sessions.first(where: { $0.id == agents[index].sessionID }),
               !session.isRunning,
               session.record.hubID != hub.id || session.record.hubFolder != hub.folder || session.record.studioID != nil {
                session.record.hubID = hub.id
                session.record.hubFolder = hub.folder
                session.record.studioID = nil
                session.record.studioFolder = nil
                session.record.studioWorkingFolder = nil
                session.record.projectFolder = nil
                session.record.codex?.folder = hub.folder
                session.onChange?(session)
            }
        }
        if let backend = request.backend { agents[index].backend = Self.clean(backend) }
        if let modelName = request.model { agents[index].model = Self.clean(modelName) }
        if let effort = request.effort { agents[index].effort = Self.clean(effort) }
        if let enabled = request.enabled { agents[index].enabled = enabled }
        if let rawQuickSkill = request.quickSkillID {
            let slug = SkillCatalog.normalizeSlug(rawQuickSkill)
            agents[index].quickSkillID = slug.isEmpty ? nil : slug
        }
        if let instructions = request.instructions {
            DeskMemory.forAgent(id).writeInstructions(instructions)
        }
        if let watchers = request.watchers {
            agents[index].watchers = Self.sanitizeWatchers(watchers)
        }
        changed()
    }

    /// Read-only listing of an Agent's current scopes plus available Studios and Projects.
    func agentScopesInfo(agentID: UUID) throws -> JSON {
        guard let deskAgent = agents.first(where: { $0.id == agentID }) else {
            throw Failure(status: 404, message: "That Agent is gone.")
        }
        var available: [Companion.DeskAgentScope] = []
        if let model {
            for studio in model.activeStudios.sorted(by: { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }) {
                available.append(.init(kind: "studio", scopeID: studio.id.uuidString, label: studio.name))
            }
            var seenFolders = Set<String>()
            for project in model.sidebarProjects.sorted(by: { $0.projectName.localizedCaseInsensitiveCompare($1.projectName) == .orderedAscending }) {
                guard let folder = project.record.projectFolder, seenFolders.insert(folder).inserted else { continue }
                available.append(.init(kind: "project", scopeID: folder, label: project.projectName))
            }
        }
        return [
            "agentID": .string(deskAgent.id.uuidString),
            "agentName": .string(deskAgent.name),
            "isGeneral": .bool(deskAgent.isGeneralScope),
            "scopes": try .value(deskAgent.effectiveScopes),
            "available": try .value(available)
        ]
    }

    private static func sameScope(_ a: Companion.DeskAgentScope, _ b: Companion.DeskAgentScope) -> Bool {
        guard a.kind == b.kind else { return false }
        if let aid = a.scopeID, let bid = b.scopeID {
            return aid.caseInsensitiveCompare(bid) == .orderedSame
        }
        return a.label.caseInsensitiveCompare(b.label) == .orderedSame
    }

    /// Creates a mandatory Allow/Deny approval card in the Agent's chat requesting to add or
    /// remove one Studio or Project from the Agent's scopes. Nothing changes until Shelby taps Allow.
    @discardableResult
    func requestAgentScopeChange(agentID: UUID, operation: String, place: String, reason: String?) throws -> JSON {
        guard let deskAgent = agents.first(where: { $0.id == agentID }) else {
            throw Failure(status: 404, message: "That Agent is gone.")
        }
        let op = operation.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard op == "add" || op == "remove" else {
            throw Failure(status: 400, message: "Operation must be add or remove.")
        }
        let rawPlace = place.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawPlace.isEmpty else {
            throw Failure(status: 400, message: "Name the Studio or Project to \(op).")
        }
        if rawPlace.caseInsensitiveCompare("general") == .orderedSame || rawPlace.caseInsensitiveCompare("all") == .orderedSame {
            throw Failure(status: 400, message: "Switching an Agent to General (all scopes) must be done in Agent Settings.")
        }
        guard let session = model?.sessions.first(where: { $0.id == deskAgent.sessionID }) else {
            throw Failure(status: 404, message: "\(deskAgent.name)'s chat session wasn't found.")
        }

        let current = deskAgent.effectiveScopes
        let targetScope: Companion.DeskAgentScope
        let afterScopes: [Companion.DeskAgentScope]

        if op == "add" {
            if deskAgent.isGeneralScope {
                throw Failure(status: 409, message: "\(deskAgent.name) is already set to General (all studios & projects).")
            }
            if let studio = model?.activeStudios.first(where: {
                $0.id.uuidString.caseInsensitiveCompare(rawPlace) == .orderedSame
                    || $0.name.caseInsensitiveCompare(rawPlace) == .orderedSame
            }) {
                targetScope = .init(kind: "studio", scopeID: studio.id.uuidString, label: studio.name)
            } else if let project = model?.sidebarProjects.first(where: {
                $0.projectName.caseInsensitiveCompare(rawPlace) == .orderedSame
                    || $0.record.projectFolder?.caseInsensitiveCompare(rawPlace) == .orderedSame
                    || $0.id.uuidString.caseInsensitiveCompare(rawPlace) == .orderedSame
            }), let folder = project.record.projectFolder {
                targetScope = .init(kind: "project", scopeID: folder, label: project.projectName)
            } else {
                let names = (model?.activeStudios.map(\.name) ?? []) + (model?.sidebarProjects.map(\.projectName) ?? [])
                let hint = names.isEmpty ? "" : " Available: \(names.joined(separator: ", "))."
                throw Failure(status: 404, message: "No Studio or Project named \u{201C}\(rawPlace)\u{201D}.\(hint)")
            }
            if current.contains(where: { Self.sameScope($0, targetScope) }) {
                throw Failure(status: 409, message: "\u{201C}\(targetScope.label)\u{201D} is already in \(deskAgent.name)'s scopes.")
            }
            afterScopes = current + [targetScope]
        } else {
            if deskAgent.isGeneralScope {
                throw Failure(status: 400, message: "\(deskAgent.name) is set to General (all scopes). Switch it to specific scopes in Agent Settings first.")
            }
            guard let matched = current.first(where: {
                $0.label.caseInsensitiveCompare(rawPlace) == .orderedSame
                    || $0.scopeID?.caseInsensitiveCompare(rawPlace) == .orderedSame
            }) else {
                throw Failure(status: 404, message: "\u{201C}\(rawPlace)\u{201D} isn't in \(deskAgent.name)'s scopes (\(deskAgent.allScopesLabel)).")
            }
            guard current.count > 1 else {
                throw Failure(status: 400, message: "Can't remove \(deskAgent.name)'s last remaining scope (switching to General must be done in Agent Settings).")
            }
            targetScope = matched
            afterScopes = current.filter { !Self.sameScope($0, matched) }
        }

        session.ensureHistory()
        let alreadyPending = session.record.items.contains { item in
            item.kind == .approval
                && item.approvalState == .pending
                && item.requestID?["chatterboxApproval"]?.string == "agentScopeChange"
                && item.requestID?["agentID"]?.string == deskAgent.id.uuidString
                && item.requestID?["operation"]?.string == op
                && (try? item.requestID?["scope"]?.decode(Companion.DeskAgentScope.self)).map { Self.sameScope($0, targetScope) } == true
        }
        if alreadyPending {
            throw Failure(status: 409, message: "An approval card to \(op) \u{201C}\(targetScope.label)\u{201D} is already waiting on Shelby.")
        }

        let kindWord = targetScope.kind == "studio" ? "Studio" : "Project"
        let ask = op == "add"
            ? "Add \(kindWord) \u{201C}\(targetScope.label)\u{201D} to \(deskAgent.name)'s scopes?"
            : "Remove \(kindWord) \u{201C}\(targetScope.label)\u{201D} from \(deskAgent.name)'s scopes?"
        let cleanReason = Self.clean(reason).map { String($0.prefix(400)) }
        var detailLines = [
            "Current: \(deskAgent.allScopesLabel)",
            "After: \(afterScopes.map(\.label).joined(separator: ", "))"
        ]
        if let cleanReason { detailLines.append("Reason: \(cleanReason)") }
        let payload: JSON = [
            "chatterboxApproval": "agentScopeChange",
            "agentID": .string(deskAgent.id.uuidString),
            "operation": .string(op),
            "scope": try JSON.value(targetScope),
            "reason": cleanReason.map(JSON.string) ?? .null
        ]
        let approvalItem = DisplayItem(
            kind: .approval,
            text: ask,
            detail: detailLines.joined(separator: "\n"),
            requestID: payload,
            approvalState: .pending,
            approvalStyle: .scope
        )
        session.record.items.append(approvalItem)
        session.record.updatedAt = Date()
        session.onChange?(session)
        changed()

        return [
            "itemID": .string(approvalItem.id.uuidString),
            "agentName": .string(deskAgent.name),
            "operation": .string(op),
            "scope": try .value(targetScope),
            "afterScopes": try .value(afterScopes),
            "message": .string("Requested approval from Shelby to \(op) \(kindWord) \u{201C}\(targetScope.label)\u{201D} \(op == "add" ? "to" : "from") \(deskAgent.name)'s scopes. Wait for Shelby to tap Allow or Deny — nothing has changed yet.")
        ]
    }

    /// Applies an approved Chatterbox scope-change card after Shelby taps Allow.
    func applyApprovedScopeChange(_ payload: JSON) throws -> String {
        guard payload["chatterboxApproval"]?.string == "agentScopeChange",
              let agentID = payload["agentID"]?.string.flatMap(UUID.init(uuidString:)),
              let op = payload["operation"]?.string,
              let scope = try? payload["scope"]?.decode(Companion.DeskAgentScope.self) else {
            throw Failure(status: 400, message: "Invalid scope approval payload.")
        }
        guard let index = agents.firstIndex(where: { $0.id == agentID }) else {
            throw Failure(status: 404, message: "That Agent is gone.")
        }
        var current = agents[index].effectiveScopes
        if op == "add" {
            if !current.contains(where: { Self.sameScope($0, scope) }) {
                current.append(scope)
            }
        } else if op == "remove" {
            current.removeAll { Self.sameScope($0, scope) }
            guard !current.isEmpty else {
                throw Failure(status: 400, message: "Can't remove the Agent's last remaining scope.")
            }
        } else {
            throw Failure(status: 400, message: "Unsupported scope operation.")
        }
        let cleaned = sanitizeScopes(current)
        guard let primary = cleaned.first else {
            throw Failure(status: 400, message: "No valid scopes remained.")
        }
        agents[index].scopeKind = primary.kind
        agents[index].scopeID = primary.scopeID
        agents[index].scopeLabel = cleaned.count == 1 ? primary.label : cleaned.map(\.label).joined(separator: ", ")
        agents[index].scopes = cleaned
        changed()
        return "\(agents[index].name)'s scopes updated: \(agents[index].allScopesLabel)"
    }

    func deleteAgent(_ id: UUID) throws {
        guard let index = agents.firstIndex(where: { $0.id == id }) else {
            throw Failure(status: 404, message: "That Agent is gone.")
        }
        let removed = agents.remove(at: index)
        // Detach and pause its automations safely rather than deleting them blindly.
        var all = ProjectAutomations.load()
        var touched = false
        for i in all.indices where all[i].agentID == id {
            all[i].agentID = nil
            all[i].enabled = false
            touched = true
        }
        if touched {
            try? ProjectAutomations.save(all)
            model?.automationsChanged()
        }
        if let session = model?.sessions.first(where: { $0.id == removed.sessionID }) {
            session.record.agentID = nil
            session.setArchived(true)
            session.onChange?(session)
        }
        changed()
    }

    func agentMemory(_ id: UUID) throws -> Companion.DeskAgentMemory {
        guard let deskAgent = agents.first(where: { $0.id == id }) else {
            throw Failure(status: 404, message: "That Agent is gone.")
        }
        let memory = DeskMemory.forAgent(deskAgent.id)
        let files = memory.listFiles(agentName: deskAgent.name, scopeLabel: deskAgent.scopeLabel)
        return Companion.DeskAgentMemory(agentID: deskAgent.id, directory: memory.directory.path, files: files)
    }

    func writeAgentMemory(_ id: UUID, path: String, content: String) throws -> Companion.DeskAgentMemory {
        guard let deskAgent = agents.first(where: { $0.id == id }) else {
            throw Failure(status: 404, message: "That Agent is gone.")
        }
        let memory = DeskMemory.forAgent(deskAgent.id)
        do {
            try memory.writeFile(relativePath: path, content: content, agentName: deskAgent.name, scopeLabel: deskAgent.scopeLabel)
        } catch {
            throw Failure(status: 400, message: error.localizedDescription)
        }
        let files = memory.listFiles(agentName: deskAgent.name, scopeLabel: deskAgent.scopeLabel)
        return Companion.DeskAgentMemory(agentID: deskAgent.id, directory: memory.directory.path, files: files)
    }

    func agentAvatar(_ id: UUID) throws -> Data? {
        guard agents.contains(where: { $0.id == id }) else {
            throw Failure(status: 404, message: "That Agent is gone.")
        }
        return DeskMemory.forAgent(id).readAvatar()
    }

    /// One undo per Agent. A later edit in the app invalidates this copy.
    private var avatarUndo: [UUID: (before: Data?, applied: SHA256.Digest)] = [:]

    func changeOwnAvatar(_ owner: Companion.DeskAgent, restore: Bool, encoded: String?) throws -> String {
        let id = owner.id
        let previous = try agentAvatar(id)
        if restore {
            guard let undo = avatarUndo[id], let current = previous, SHA256.hash(data: current) == undo.applied else {
                throw RuntimeFailure("There’s no matching avatar change to undo in this service session.")
            }
            if let data = undo.before { try saveAvatarPNG(data, id: id) }
            else { try deleteAgentAvatar(id) }
            guard try agentAvatar(id) == undo.before else { throw RuntimeFailure("Couldn’t verify the restored profile picture.") }
            return "Restored \(owner.name)’s previous picture."
        }
        guard let encoded, encoded.utf8.count <= 22_369_624, let data = Data(base64Encoded: encoded),
              data.count <= 16 * 1024 * 1024, let png = Self.normalizeAvatarPNG(data) else {
            throw RuntimeFailure("Choose a valid image up to 16 MB.")
        }
        if previous == png { return "\(owner.name) already uses this picture." }
        try saveAvatarPNG(png, id: id)
        guard try agentAvatar(id) == png else { throw RuntimeFailure("Couldn’t verify the saved profile picture.") }
        avatarUndo[id] = (previous, SHA256.hash(data: png))
        return "Updated \(owner.name)’s profile picture."
    }

    func setAgentAvatar(_ id: UUID, data: Data) throws {
        guard agents.contains(where: { $0.id == id }) else {
            throw Failure(status: 404, message: "That Agent is gone.")
        }
        guard !data.isEmpty, data.count <= 16 * 1024 * 1024 else {
            throw Failure(status: 400, message: "Profile picture must be under 16 MB.")
        }
        try saveAvatarPNG(Self.normalizeAvatarPNG(data) ?? data, id: id)
    }

    private func saveAvatarPNG(_ normalized: Data, id: UUID) throws {
        do {
            try DeskMemory.forAgent(id).writeAvatar(normalized)
            avatarUndo[id] = nil
        } catch {
            throw Failure(status: 400, message: error.localizedDescription)
        }
        changed()
    }

    func deleteAgentAvatar(_ id: UUID) throws {
        guard agents.contains(where: { $0.id == id }) else {
            throw Failure(status: 404, message: "That Agent is gone.")
        }
        DeskMemory.forAgent(id).deleteAvatar()
        avatarUndo[id] = nil
        changed()
    }

    /// Normalizes an uploaded profile picture to a compact ≤512×512 PNG while preserving alpha & orientation.
    private static func normalizeAvatarPNG(_ data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: 512
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }

    func adoptAutomation(_ automationID: UUID, agentID: UUID) throws {
        guard let deskAgent = agents.first(where: { $0.id == agentID }) else {
            throw Failure(status: 404, message: "That Agent is gone.")
        }
        var all = ProjectAutomations.load()
        let ids = ProjectAutomations.setAgent(automationID, agent: deskAgent, in: &all)
        guard !ids.isEmpty else { throw Failure(status: 404, message: "That automation is gone.") }
        try ProjectAutomations.save(all)
        model?.automationsChanged()
        changed()
    }

    /// One-click migration of the legacy `USAA Updates` routine + DeskMemory into USA Archery Agent.
    @discardableResult
    func migrateUSAAUpdates() throws -> Companion.DeskAgent {
        let allAutomations = ProjectAutomations.load()
        let routine = try ProjectAutomations.deskSourceRoutine(in: allAutomations)
        guard let first = routine.first else { throw Failure(status: 404, message: "No legacy Desk source routine found.") }
        let studio = model?.activeStudios.first { $0.name.localizedCaseInsensitiveContains("Archery") || $0.name.localizedCaseInsensitiveContains("USAA") }
        let deskAgent = try createAgent(.init(
            name: studio.map { "\($0.name) Agent" } ?? "USA Archery Agent",
            scopeKind: studio != nil ? "studio" : "general",
            scopeID: studio?.id.uuidString,
            scopeLabel: studio?.name ?? "USA Archery",
            backend: first.backend,
            model: first.model,
            effort: first.effort,
            existingSessionID: first.reportSessionID
        ))
        // Copy existing shared Desk/memory files into the new Agent's isolated memory directory.
        let legacy = DeskMemory()
        let dest = DeskMemory.forAgent(deskAgent.id)
        dest.ensure(agentName: deskAgent.name, scopeLabel: deskAgent.scopeLabel)
        let fm = FileManager.default
        if let items = try? fm.contentsOfDirectory(atPath: legacy.directory.path) {
            for item in items {
                let src = legacy.directory.appendingPathComponent(item)
                let dst = dest.directory.appendingPathComponent(item)
                try? fm.removeItem(at: dst)
                try? fm.copyItem(at: src, to: dst)
            }
        }
        try adoptAutomation(first.id, agentID: deskAgent.id)
        return deskAgent
    }

    /// Triggers an immediate run for an Agent: one specific automation, its enabled automations,
    /// or an ad-hoc check run using the Agent's standing instructions (or a specific quick Skill).
    func runAgent(_ id: UUID, automationID: UUID? = nil, skillID: String? = nil) throws {
        guard let deskAgent = agents.first(where: { $0.id == id }) else {
            throw Failure(status: 404, message: "That Agent is gone.")
        }
        // Serialize per Agent: never overlap two runs for the same Agent.
        if let model, model.sessions.contains(where: {
            $0.record.archivedAt == nil && $0.record.agentID == id && $0.record.automationID != nil
                && ($0.isRunning || $0.record.pressureHold != nil)
        }) {
            throw Failure(status: 409, message: "\(deskAgent.name) is already running a check.")
        }
        let all = ProjectAutomations.load()
        let owned = ProjectAutomations.routines(in: all).filter { $0.first?.agentID == id }
        let target: ProjectAutomation
        if let rawSkill = skillID.map(SkillCatalog.normalizeSlug), !rawSkill.isEmpty {
            let entry = SkillCatalog.entry(id: rawSkill)
            let skillName = entry?.name ?? SkillCatalog.humanizeSlug(rawSkill)
            let skillPrompt: String
            if let entry {
                skillPrompt = "Run the \u{201C}\(skillName)\u{201D} skill from `\(entry.skillFilePath)`. Read that SKILL.md first and carry out its procedure for \(deskAgent.displayScopeLabel), then summarize what you did and update the Desk if needed."
            } else {
                skillPrompt = "Run the \u{201C}\(skillName)\u{201D} skill for \(deskAgent.displayScopeLabel), then summarize what you did and update the Desk if needed."
            }
            target = ProjectAutomation(
                id: UUID(), projectFolder: nil, reportSessionID: deskAgent.sessionID,
                reportSessionTitle: deskAgent.name, agentID: deskAgent.id,
                title: skillName, template: .custom,
                instructions: skillPrompt,
                backend: deskAgent.backend, model: deskAgent.model, effort: deskAgent.effort
            )
        } else if let automationID {
            guard let match = owned.first(where: { $0.contains { $0.id == automationID } })?.first else {
                throw Failure(status: 404, message: "That automation doesn't belong to \(deskAgent.name).")
            }
            target = match
        } else if let first = owned.first(where: { $0.contains(where: \.enabled) })?.first ?? owned.first?.first {
            target = first
        } else {
            // Ad-hoc check using the Agent's own standing instructions.
            target = ProjectAutomation(
                id: UUID(), projectFolder: nil, reportSessionID: deskAgent.sessionID,
                reportSessionTitle: deskAgent.name, agentID: deskAgent.id,
                title: "Check now", template: .custom,
                instructions: DeskMemory.forAgent(deskAgent.id).read("instructions.md"),
                backend: deskAgent.backend, model: deskAgent.model, effort: deskAgent.effort
            )
        }
        agentRunChanges[id] = 0
        agentRunDelegations[id] = 0
        #if CHATTERBOX_HEADLESS
        guard let runner = AutomationRunner.shared else { throw Failure(status: 503, message: "Automations aren't running yet.") }
        _ = try runner.run(target, manual: true)
        model?.automationsChanged()
        changed()
        #else
        _ = target
        throw Failure(status: 503, message: "Agent runs execute in Chatterbox's background service.")
        #endif
    }

    /// Called when an Agent's automation sidequest finishes. Returns true if Desk cards changed
    /// or messages were delegated to project threads during the run.
    @discardableResult
    func recordAgentRunEnded(agentID: UUID, runSessionID: UUID, summary: String?) -> Bool {
        let count = agentRunChanges.removeValue(forKey: agentID) ?? 0
        let delegated = agentRunDelegations.removeValue(forKey: agentID) ?? 0
        if let index = agents.firstIndex(where: { $0.id == agentID }) {
            agents[index].lastCheckedAt = Self.wholeSeconds()
            var parts: [String] = []
            if count > 0 { parts.append("\(count) update\(count == 1 ? "" : "s")") }
            if delegated > 0 { parts.append("\(delegated) delegated") }
            if !parts.isEmpty {
                agents[index].lastSummary = parts.joined(separator: " · ")
            } else if let cleaned = Self.clean(summary), !cleaned.lowercased().hasPrefix("no changes") {
                agents[index].lastSummary = Self.short(cleaned, limit: 80)
            } else {
                agents[index].lastSummary = "No changes"
            }
            changed()
        }
        return count > 0 || delegated > 0
    }

    /// Surgical update to an existing Desk card (used by Agents and `desk update`).
    func updateTask(_ id: UUID, _ request: Companion.DeskTaskUpdateRequest, ready: Bool? = nil, requireChatID: UUID? = nil) throws {
        guard let index = tasks.firstIndex(where: { $0.id == id }) else {
            throw Failure(status: 404, message: "That task is gone.")
        }
        if let requireChatID {
            guard tasks[index].isOpen, tasks[index].chatID == requireChatID else {
                throw Failure(status: 403, message: "A thread can only update its own open Desk card.")
            }
        }
        let deskAgent = request.agentID.flatMap { aid in agents.first { $0.id == aid } }
        if let deskAgent { try assertInScope(task: tasks[index], agent: deskAgent) }
        if let ready {
            guard request.hold != true, request.resume != true, tasks[index].isOpen,
                  tasks[index].heldAt == nil, let chat = tasks[index].chatID,
                  let session = model?.sessions.first(where: { $0.id == chat && $0.record.archivedAt == nil })
            else { throw Failure(status: 409, message: "Review requires an open, linked task. Resume a held task first.") }
            session.ensureHistory()
            tasks[index].sentDraftTurn = nil
            tasks[index].draftReview = DraftReview(ready: ready, userID: session.items.last { $0.kind == .user && $0.automatic != true }?.id,
                                                   subject: ready ? Self.clean(request.agentNote).map { Self.short($0, limit: 120) } : nil,
                                                   changedAt: Self.wholeSeconds(), manual: true)
            silences.removeAll { $0.chatID == chat && ($0.kind == "reply" || $0.kind == "ready") }
        }
        if let title = Self.clean(request.title) {
            tasks[index].text = String(title.prefix(400))
        }
        if let note = request.note {
            tasks[index].note = Self.clean(note).map { String($0.prefix(4_000)) }
        }
        if let extra = Self.clean(request.appendNote) {
            let existing = tasks[index].note?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let merged = existing.isEmpty ? extra : "\(existing)\n\(extra)"
            tasks[index].note = String(merged.prefix(4_000))
        }
        if let goal = request.goal {
            tasks[index].goal = Self.clean(goal).map { String($0.prefix(4_000)) }
        }
        if let placeName = Self.clean(request.place) {
            let choices = choices()
            let resolved: Companion.DeskPlace?
            if ["loose", "loose session", "none", "no place"].contains(placeName.lowercased()) {
                resolved = Self.loose
            } else if let match = PlaceSuggestion.named(placeName, among: choices) {
                resolved = Self.place(match)
            } else {
                throw Failure(status: 404, message: "No single Studio or project is called \(placeName).")
            }
            if let deskAgent { try assertInScope(place: resolved, agent: deskAgent) }
            tasks[index].proposed = resolved
        }
        if request.hold == true || request.resume == true {
            guard tasks[index].isOpen else { throw Failure(status: 409, message: "That task is already complete.") }
        }
        if request.hold == true, request.holdReason == "response", tasks[index].draftReview?.ready == true, tasks[index].heldAt == nil {
            tasks[index].markDraftSent()
        } else if request.hold == true {
            if tasks[index].heldAt == nil { tasks[index].heldAt = Self.wholeSeconds() }
            tasks[index].heldReason = Self.clean(request.holdReason)
        } else if request.resume == true {
            tasks[index].heldAt = nil
            tasks[index].heldReason = nil
        }
        if let deskAgent {
            tasks[index].agentID = deskAgent.id
            tasks[index].lastUpdatedByAgentAt = Self.wholeSeconds()
            tasks[index].lastAgentNote = Self.clean(request.agentNote)
                ?? Self.clean(request.appendNote)
                ?? Self.clean(request.note)
                ?? (request.resume == true ? "Resumed from On hold" : "Updated card")
            agentRunChanges[deskAgent.id, default: 0] += 1
        }
        changed()
    }

    /// Flags a tracked card with a one-tap "Mark Done" suggestion when an upstream source says it's complete.
    func suggestDone(_ id: UUID, reason: String, agentID: UUID?) throws {
        guard let index = tasks.firstIndex(where: { $0.id == id }) else {
            throw Failure(status: 404, message: "That task is gone.")
        }
        let cleaned = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { throw Failure(status: 400, message: "Give a short reason for suggesting Done.") }
        let deskAgent = agentID.flatMap { aid in agents.first { $0.id == aid } }
        if let deskAgent { try assertInScope(task: tasks[index], agent: deskAgent) }
        tasks[index].suggestedDoneReason = String(cleaned.prefix(300))
        // If the card was waiting on hold and upstream finished, bring it back so Shelby sees Mark Done.
        if tasks[index].heldAt != nil {
            tasks[index].heldAt = nil
            tasks[index].heldReason = nil
        }
        if let deskAgent {
            tasks[index].agentID = deskAgent.id
            tasks[index].lastUpdatedByAgentAt = Self.wholeSeconds()
            tasks[index].lastAgentNote = "Suggested Done: \(String(cleaned.prefix(160)))"
            agentRunChanges[deskAgent.id, default: 0] += 1
        }
        changed()
    }
}

/// Tasks from ClickUp and email (plans/source-linked-tasks.md): reading a source reference, and
/// whether what the source last said agrees with the task's column. Warn only.
enum DeskOriginRules {
    enum Column { case todo, working, needsYou, review, done }

    static func sameSource(_ a: Companion.DeskOrigin, _ b: Companion.DeskOrigin) -> Bool {
        guard a.kind == b.kind else { return false }
        // ClickUp IDs are case-insensitive; email IDs are opaque and case-sensitive.
        return a.kind == "clickup" ? a.id.caseInsensitiveCompare(b.id) == .orderedSame : a.id == b.id
    }

    /// Source buttons open web pages, never arbitrary application commands or local files.
    static func sourceURL(_ value: String) throws -> String {
        guard let url = URL(string: value), let scheme = url.scheme?.lowercased(),
              ["https", "http"].contains(scheme), let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil else {
            throw DeskStore.Failure(status: 400, message: "Give an http or https link to the source.")
        }
        return value
    }

    /// "clickup:<id or link>", "email:<message id>", or a bare ClickUp link.
    static func parse(_ ref: String) -> Companion.DeskOrigin? {
        let ref = ref.trimmingCharacters(in: .whitespacesAndNewlines)
        if let found = clickUp(in: ref), !ref.lowercased().hasPrefix("email:") { return found }
        guard let colon = ref.firstIndex(of: ":") else { return nil }
        let kind = ref[..<colon].lowercased()
        let id = ref[ref.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        guard !id.isEmpty, id.count <= 500 else { return nil }
        switch kind {
        case "clickup": return .init(kind: "clickup", id: id.hasPrefix("#") ? String(id.dropFirst()) : id)
        case "email", "mail", "outlook": return .init(kind: "email", id: id)
        default: return nil
        }
    }

    /// The first ClickUp task link in `text` (app.clickup.com/t/<id>, or /t/<team>/<custom id>).
    static func clickUp(in text: String) -> Companion.DeskOrigin? {
        guard let range = text.range(of: #"https?://app\.clickup\.com/t/[A-Za-z0-9_/-]+"#, options: .regularExpression) else { return nil }
        let url = String(text[range])
        guard let id = url.split(separator: "/").last.map(String.init), !id.isEmpty, id != "t" else { return nil }
        return .init(kind: "clickup", id: id, url: url)
    }

    /// Where the source disagrees with the board. `since` is when the task reached its column
    /// (added, linked, finished its reply, completed): an email reply after it is news.
    static func check(_ origin: Companion.DeskOrigin?, column: Column, since: Date) -> Companion.DeskOriginCheck? {
        guard let origin, let raw = origin.status?.trimmingCharacters(in: .whitespaces), !raw.isEmpty else { return nil }
        let status = raw.lowercased()
        let shown = raw.prefix(1).uppercased() + raw.dropFirst()
        if origin.kind == "email" {
            guard status == "new reply", (origin.replyAt ?? origin.checkedAt ?? .distantPast) >= since else { return nil }
            let who = origin.replyFrom ?? "them"
            let when = column == .done ? " since this was marked Done" : column == .review ? " since this was ready for review" : ""
            return .init(warning: "New reply from \(who)\(when)", writeBack: "Draft the reply to \(who)")
        }
        let closed = ["complete", "completed", "closed", "done", "resolved", "shipped"].contains(status)
        let notStarted = ["to do", "todo", "open", "backlog", "new", "not started", "pending"].contains(status)
        if column == .done {
            return closed ? nil : .init(warning: "ClickUp still says \(shown)", writeBack: "Mark the ClickUp task complete")
        }
        if closed { return .init(warning: "ClickUp says \(shown)", match: "done") }
        if notStarted, column != .todo { return .init(warning: "ClickUp still says \(shown)", writeBack: "Set ClickUp to In progress") }
        return nil
    }
}

struct WorkDestination {
    let hub: Hub
    let folder: String
    let name: String
}
