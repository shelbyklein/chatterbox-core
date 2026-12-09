import AppKit
import Observation
import SwiftUI
import UniformTypeIdentifiers

// The Desk on the Mac, a board: To do · Working · Needs you · Review · Done.
// plans/front-desk.md, plans/desk-board.md
//
// Home's first page: Desk at the top of its left column, the toolbar's Desk button, and
// Go > Desk (⌘0). Needs you and Working come from the sessions this Mac already has (the same
// pending approvals, plans and questions their cards show), so Approve here is the chat's own
// Approve. Requests waiting to be placed (To do), the places they can go, replies that ask you
// something, what was silenced, sessions ready to mark complete and those done come from the
// background service: socket operation "desk" (action get, add, start, ignore, silence,
// complete, reopen, places, threads or options, with the HTTP API's bodies and replies), which
// sends "desk.changed" when they change. Start opens a step
// (DeskStartPopover): the place, a session already there doing the same work to continue, or
// the agent and model for a new one (in a project, a work thread of its session). What starts
// runs in the background, with a note to open it.
//
// Tasks (plans/work-threads.md): a request stays a task once started, linked to its thread.
// Working, Ready and Done show only threads carrying a task (the service's `linked`); Needs you
// shows every thread, marking those that aren't tasks, with Make this a task. To do cards can
// Link a thread; task cards Unlink.

/// A session waiting on you, with what it asks.
struct DeskNeed: Identifiable, Equatable {
    var waiting: Companion.DeskWaiting
    /// An approval's command or files, shown under what it asks.
    var detail: String? = nil
    var id: UUID { waiting.id }
    /// Approvals and plans are answered here; questions and replies open the session.
    var canDecide: Bool { waiting.kind == "approval" || waiting.kind == "plan" }
    /// What silencing it hides: the item, or for a reply (its id is the session's) the question it asks.
    var silenceKey: String { Self.silenceKey(chatID: waiting.chatID, id: waiting.id, reply: waiting.kind == "reply" ? waiting.text : nil) }
    static func silenceKey(chatID: UUID, id: UUID, reply text: String? = nil) -> String {
        "\(chatID.uuidString)|\(id.uuidString)" + (text.map { "|" + $0 } ?? "")
    }
}

/// Which Desk columns are collapsed to a narrow strip. An empty column closes by itself and
/// opens when something lands in it; a click overrides that for the column, either way, until
/// the override matches what it would do anyway. Kept in preferences as "todo:closed,done:open".
enum DeskColumnFolds {
    static let key = "deskColumnFolds"
    private static func overrides(_ stored: String) -> [String: String] {
        Dictionary(stored.split(separator: ",").compactMap { part -> (String, String)? in
            let pair = part.split(separator: ":").map(String.init)
            return pair.count == 2 ? (pair[0], pair[1]) : nil
        }, uniquingKeysWith: { _, last in last })
    }
    static func isCollapsed(_ column: String, count: Int, in stored: String) -> Bool {
        switch overrides(stored)[column] {
        case "closed": true
        case "open": false
        default: count == 0
        }
    }
    static func toggled(_ column: String, count: Int, in stored: String) -> String {
        var all = overrides(stored)
        let collapse = !isCollapsed(column, count: count, in: stored)
        // Back to automatic when that's what it would do by itself.
        all[column] = collapse == (count == 0) ? nil : (collapse ? "closed" : "open")
        return all.sorted { $0.key < $1.key }.map { "\($0.key):\($0.value)" }.joined(separator: ",")
    }
}

/// What the Desk shows: the board's columns (plans/desk-board.md). A column with nothing in it
/// says so in one quiet line.
struct DeskSections: Equatable {
    /// The columns, left to right: To do, Active, Waiting, Done.
    enum Section: String, CaseIterable, Identifiable {
        case todo = "To do", active = "Active", waiting = "Waiting", done = "Done"
        var id: String { key }
        /// For DeskDebug's frames ("section:active").
        var key: String {
            switch self {
            case .todo: "todo"
            case .active: "active"
            case .waiting: "waiting"
            case .done: "done"
            }
        }
        var empty: String {
            switch self {
            case .todo: "Nothing waiting to start."
            case .active: "No active tasks."
            case .waiting: "Nothing waiting on others."
            case .done: "Nothing completed this week."
            }
        }
    }

    var needsYou: [DeskNeed] = []
    var incoming: [Companion.DeskRequest] = []
    var working: [Companion.DeskWorking] = []
    var ready: [Companion.DeskReady] = []
    var onHold: [Companion.DeskHeld] = []
    var done: [Companion.DeskDone] = []
    /// Silenced (on any device), still waiting in their sessions: the quiet row at the foot of
    /// Needs you, each with Unsilence. Not counted in Needs you.
    var silenced: [Companion.DeskWaiting] = []

    func count(_ section: Section) -> Int {
        switch section {
        case .todo: incoming.count
        case .active: needsYou.count + working.count + ready.count
        case .waiting: onHold.count
        case .done: done.count
        }
    }
    var summary: String {
        Self.summary(needsYou: needsYou.count, incoming: incoming.count, active: needsYou.count + working.count + ready.count, waiting: onHold.count)
    }
    /// What needs acting on: the toolbar's Desk badge. Not what's ready to mark complete:
    /// nothing waits on that.
    var actionCount: Int { needsYou.count + incoming.count }

    /// The header's line: "2 need you · 1 to do · 5 active · 2 waiting".
    static func summary(needsYou: Int, incoming: Int, active: Int, waiting: Int = 0) -> String {
        var parts: [String] = []
        if needsYou > 0 { parts.append("\(needsYou) need\(needsYou == 1 ? "s" : "") you") }
        if incoming > 0 { parts.append("\(incoming) to do") }
        if active > 0 { parts.append("\(active) active") }
        if waiting > 0 { parts.append("\(waiting) waiting") }
        return parts.isEmpty ? "All clear" : parts.joined(separator: " · ")
    }

    struct TagSummary: Identifiable, Hashable {
        var id: String { name.lowercased() }
        var name: String
        var kind: String?
        var openCount: Int
        var totalCount: Int
    }

    func filtered(by filter: Companion.DeskTagFilter, placeForRequest: (Companion.DeskRequest) -> Companion.DeskPlace?) -> DeskSections {
        guard filter != .all else { return self }
        return DeskSections(
            needsYou: needsYou.filter { filter.matches($0.waiting.place) },
            incoming: incoming.filter { filter.matches(placeForRequest($0)) },
            working: working.filter { filter.matches($0.place) },
            ready: ready.filter { filter.matches($0.place) },
            onHold: onHold.filter { filter.matches($0.place) },
            done: done.filter { filter.matches($0.place) },
            silenced: silenced.filter { filter.matches($0.place) }
        )
    }

    func tagSummaries(knownPlaces: [Companion.DeskPlace], placeForRequest: (Companion.DeskRequest) -> Companion.DeskPlace?) -> (tags: [TagSummary], untaggedOpen: Int, untaggedTotal: Int, totalOpen: Int) {
        var kindsByKey: [String: (name: String, kind: String)] = [:]
        for place in knownPlaces where place.kind != "loose" {
            kindsByKey[place.name.lowercased()] = (place.name, place.kind)
        }
        var openCounts: [String: Int] = [:]
        var totalCounts: [String: Int] = [:]
        var names: [String: String] = [:]
        var untaggedOpen = 0
        var untaggedTotal = 0
        var totalOpen = 0

        func record(_ raw: String?, kind: String? = nil, isOpen: Bool) {
            if isOpen { totalOpen += 1 }
            guard let tag = Companion.DeskTagFilter.tag(for: raw) else {
                if isOpen { untaggedOpen += 1 }
                untaggedTotal += 1
                return
            }
            let key = tag.lowercased()
            if names[key] == nil { names[key] = kindsByKey[key]?.name ?? tag }
            if let kind, kind != "loose", kindsByKey[key] == nil { kindsByKey[key] = (tag, kind) }
            if isOpen { openCounts[key, default: 0] += 1 }
            totalCounts[key, default: 0] += 1
        }

        for req in incoming {
            let p = placeForRequest(req)
            record(Companion.DeskTagFilter.tag(for: p), kind: p?.kind, isOpen: true)
        }
        for item in working { record(item.place, isOpen: true) }
        for need in needsYou { record(need.waiting.place, isOpen: true) }
        for item in ready { record(item.place, isOpen: true) }
        for item in onHold { record(item.place, isOpen: true) }
        for item in done { record(item.place, isOpen: false) }

        let tags = totalCounts.keys.map { key in
            TagSummary(
                name: names[key] ?? key,
                kind: kindsByKey[key]?.kind,
                openCount: openCounts[key] ?? 0,
                totalCount: totalCounts[key] ?? 0
            )
        }
        .sorted { lhs, rhs in
            if lhs.openCount != rhs.openCount { return lhs.openCount > rhs.openCount }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
        return (tags, untaggedOpen, untaggedTotal, totalOpen)
    }
}

/// The Desk's state: the service's Desk, and the Desk's actions. One for the app (`shared`);
/// tests make their own with a stand-in Desk and transport.
@MainActor
@Observable
final class DeskModel {
    static let shared = DeskModel()
    /// Sends one "desk" request (its body) and returns the reply.
    typealias Transport = @MainActor (_ body: JSON, _ timeout: Duration) async throws -> JSON

    /// The service's Desk: requests to place, and replies that ask you something.
    private(set) var snapshot: Companion.Desk?
    /// Where requests can go (the "places" action), loaded when a place is being chosen.
    private(set) var places: [Companion.DeskPlace] = []
    private(set) var loadingPlaces = false
    /// A place chosen from the place chip, by request, until it starts.
    private(set) var chosen: [UUID: Companion.DeskPlace] = [:]
    /// Requests being started or ignored.
    private(set) var busy: Set<UUID> = []
    /// Waiting things being silenced here (DeskNeed.silenceKey, readyKey), hidden until the service answers.
    private(set) var silencing: Set<String> = []
    /// Sessions being marked complete, reopened, or dismissed from Done here, hidden until the service answers.
    private(set) var completing: Set<UUID> = []
    private(set) var reopening: Set<UUID> = []
    private(set) var dismissingDone: Set<UUID> = []
    /// Silenced things being put back (DeskNeed.silenceKey), off the silenced list until the service answers.
    private(set) var unsilencing: Set<String> = []
    /// Show on the Desk switches sent and not yet confirmed: shown as switched meanwhile.
    private(set) var following: [UUID: Bool] = [:]
    /// Tasks being unlinked here, and threads being made tasks, until the service answers.
    private(set) var unlinking: Set<UUID> = []
    private(set) var tasking: Set<UUID> = []
    /// The last thing silenced here: a few seconds to Undo it.
    var silencedNote: DeskNeed?
    private(set) var adding = false
    private(set) var checkingSources = false
    private(set) var runningAgents: Set<UUID> = []
    var agents: [Companion.DeskAgent] { snapshot?.agents ?? [] }
    /// What last went wrong, shown under the header.
    var problem: String?
    /// The last request started (or continued) here: it runs in the background, with a note to open it.
    var startedNote: (name: String, chat: UUID, continued: Bool)?
    /// The service is older than the Desk: no requests until it restarts.
    private(set) var unsupported = false
    /// Approvals and plans answered here, hidden while the session catches up.
    private var answered: [UUID: Date] = [:]

    /// Where "desk" requests go: the background service unless a test gives its own.
    @ObservationIgnored var transport: Transport?
    @ObservationIgnored private var watchers = 0
    @ObservationIgnored private var refreshing: Task<Void, Never>?
    @ObservationIgnored private var refreshAgain = false
    @ObservationIgnored private var soon: Task<Void, Never>?

    init(snapshot: Companion.Desk? = nil, places: [Companion.DeskPlace] = [], transport: Transport? = nil) {
        self.snapshot = snapshot
        self.places = places
        self.transport = transport
    }

    // MARK: Loading

    func checkSources() async {
        guard !checkingSources, snapshot?.sourcePull?.isRunning != true else { return }
        checkingSources = true
        defer { checkingSources = false }
        do {
            load(try await send(["action": "checkSources"]).decode(Companion.Desk.self))
            problem = nil
        } catch { note(error, "check source updates") }
    }

    @discardableResult
    func createAgent(_ request: Companion.DeskAgentCreateRequest) async -> Companion.DeskAgent? {
        do {
            var body = (try JSON.value(request)).object ?? [:]
            body["action"] = .string("createAgent")
            let reply = try await send(body)
            load(try reply.decode(Companion.Desk.self))
            problem = nil
            return try? reply["agent"]?.decode(Companion.DeskAgent.self)
        } catch { note(error, "create the Agent"); return nil }
    }

    func updateAgent(_ id: UUID, _ request: Companion.DeskAgentUpdateRequest) async {
        do {
            var body = (try JSON.value(request)).object ?? [:]
            body["action"] = .string("updateAgent")
            body["id"] = .string(id.uuidString)
            load(try await send(body).decode(Companion.Desk.self))
            problem = nil
        } catch { note(error, "update the Agent") }
    }

    func deleteAgent(_ id: UUID) async {
        do {
            load(try await send(["action": "deleteAgent", "id": .string(id.uuidString)]).decode(Companion.Desk.self))
            problem = nil
        } catch { note(error, "remove the Agent") }
    }

    func runAgent(_ id: UUID, automationID: UUID? = nil) async {
        guard !runningAgents.contains(id) else { return }
        runningAgents.insert(id)
        defer { runningAgents.remove(id) }
        do {
            var body: [String: JSON] = ["action": "runAgent", "id": .string(id.uuidString)]
            if let automationID { body["automationID"] = .string(automationID.uuidString) }
            load(try await send(body).decode(Companion.Desk.self))
            problem = nil
        } catch { note(error, "run the Agent") }
    }

    func checkAgentWatchers(_ id: UUID, watcherID: UUID? = nil) async {
        do {
            var body: [String: JSON] = ["action": "checkAgentWatchers", "id": .string(id.uuidString)]
            if let watcherID { body["watcherID"] = .string(watcherID.uuidString) }
            load(try await send(body).decode(Companion.Desk.self))
            problem = nil
        } catch { note(error, "check the Agent's watchers") }
    }

    @discardableResult
    func migrateUSAAUpdates() async -> Companion.DeskAgent? {
        do {
            let reply = try await send(["action": "migrateUSAA"])
            load(try reply.decode(Companion.Desk.self))
            problem = nil
            return try? reply["agent"]?.decode(Companion.DeskAgent.self)
        } catch { note(error, "migrate USAA Updates"); return nil }
    }

    func agentMemory(_ id: UUID, name: String? = nil, scopeLabel: String? = nil) async -> Companion.DeskAgentMemory? {
        if canReachService {
            do {
                let reply = try await send(["action": "agentMemory", "id": .string(id.uuidString)])
                problem = nil
                return try reply.decode(Companion.DeskAgentMemory.self)
            } catch {
                note(error, "load Agent memory")
            }
        }
        let memory = DeskMemory.forAgent(id)
        return Companion.DeskAgentMemory(
            agentID: id,
            directory: memory.directory.path,
            files: memory.listFiles(agentName: name, scopeLabel: scopeLabel)
        )
    }

    func writeAgentMemory(_ id: UUID, path: String, content: String, name: String? = nil, scopeLabel: String? = nil) async -> Companion.DeskAgentMemory? {
        if canReachService {
            do {
                let reply = try await send([
                    "action": "writeAgentMemory",
                    "id": .string(id.uuidString),
                    "path": .string(path),
                    "content": .string(content)
                ])
                problem = nil
                return try reply.decode(Companion.DeskAgentMemory.self)
            } catch {
                note(error, "save Agent memory")
                return nil
            }
        }
        let memory = DeskMemory.forAgent(id)
        do {
            try memory.writeFile(relativePath: path, content: content, agentName: name, scopeLabel: scopeLabel)
            return Companion.DeskAgentMemory(
                agentID: id,
                directory: memory.directory.path,
                files: memory.listFiles(agentName: name, scopeLabel: scopeLabel)
            )
        } catch {
            note(error, "save Agent memory")
            return nil
        }
    }

    func setAgentAvatar(_ id: UUID, data: Data) async {
        if canReachService {
            do {
                load(try await send(["action": "setAgentAvatar", "id": .string(id.uuidString), "data": .string(data.base64EncodedString())]).decode(Companion.Desk.self))
                problem = nil
            } catch { note(error, "update profile picture") }
            return
        }
        do {
            try DeskStore.shared.setAgentAvatar(id, data: data)
            load(DeskStore.shared.snapshot())
        } catch {
            note(error, "update profile picture")
        }
    }

    func deleteAgentAvatar(_ id: UUID) async {
        if canReachService {
            do {
                load(try await send(["action": "deleteAgentAvatar", "id": .string(id.uuidString)]).decode(Companion.Desk.self))
                problem = nil
            } catch { note(error, "remove profile picture") }
            return
        }
        do {
            try DeskStore.shared.deleteAgentAvatar(id)
            load(DeskStore.shared.snapshot())
        } catch {
            note(error, "remove profile picture")
        }
    }

    /// The service's Desk as it is now (a reply, an event, or a test's stand-in).
    func load(_ desk: Companion.Desk) {
        snapshot = desk
        let ids = Set(desk.incoming.map(\.id))
        if chosen.keys.contains(where: { !ids.contains($0) }) { chosen = chosen.filter { ids.contains($0.key) } }
    }

    private var canReachService: Bool { transport != nil || (RuntimeClient.usesDaemon && RuntimeClient.shared.connected) }

    /// Asks the service for its Desk; one request at a time, again once if asked meanwhile.
    func refresh() {
        guard canReachService, !unsupported else { return }
        guard refreshing == nil else { refreshAgain = true; return }
        refreshing = Task { [weak self] in
            guard let self else { return }
            repeat {
                refreshAgain = false
                do {
                    load(try await send(["action": "get"]).decode(Companion.Desk.self))
                    if problem != nil, !unsupported { problem = nil }
                } catch { note(error, "load the Desk") }
            } while refreshAgain && !unsupported
            refreshing = nil
        }
    }

    /// While the Desk shows, a changed session can change what it asks (a reply's question).
    func appeared() { watchers += 1; refresh() }
    func disappeared() { watchers = max(0, watchers - 1) }

    /// From AppModel.runtimeEvent: every event the service sends the app.
    func runtimeEvent(_ event: RuntimeEvent) {
        switch event.kind {
        case "desk.changed":
            if let desk = try? event.payload?.decode(Companion.Desk.self) { load(desk) } else { refresh() }
        case "runtime.resync":
            // Connected (again): the service may have restarted with the Desk.
            unsupported = false
            refresh()
        case "chat.changed", "chat.created", "chat.deleted":
            if watchers > 0 { refreshSoon() }
        default:
            break
        }
    }

    private func refreshSoon() {
        guard soon == nil else { return }
        soon = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            self?.soon = nil
            self?.refresh()
        }
    }

    private func send(_ body: [String: JSON], timeout: Duration = .seconds(15)) async throws -> JSON {
        if let transport { return try await transport(.object(body), timeout) }
        return try await RuntimeClient.shared.request("desk", body: .object(body), timeout: timeout)
    }

    private func note(_ error: Error, _ doing: String) {
        let text = error.localizedDescription
        if text.contains("unsupported_operation") {
            unsupported = true
            problem = "Requests to place show here once the background service restarts with this version of Chatterbox."
        } else {
            problem = "Couldn't \(doing): \(text)"
        }
    }

    // MARK: What it shows

    /// Needs you and Working from this Mac's sessions; To do (incoming requests), replies that
    /// ask you something, what was silenced, Review and Done from the service's
    /// Desk. As the service has it for the phone: a session's oldest request not silenced,
    /// newest sessions first; Needs you wins over Working, and a session waiting only on what
    /// was silenced is in neither. A ready session this Mac sees working, waiting or archived
    /// again leaves Ready before the service says so; a done one unarchived leaves Done.
    func sections(in model: AppModel, now: Date = Date()) -> DeskSections {
        let carried = openTasks
        // Only sessions on the Desk: a task's or one followed, and their sidequests (every
        // session from a service older than following).
        let onDesk: (ChatSession) -> Bool = snapshot?.followed.map { followed in
            DeskStore.onDesk(followed: Set(followed), carrying: Set(carried?.keys.map { $0 } ?? []),
                             byID: Dictionary(model.sessions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }))
        } ?? { _ in true }
        let sessions = model.activeSessions.filter(onDesk)
        let heldChats = Set((snapshot?.onHold ?? []).compactMap(\.chatID))
        var needs: [(date: Date, need: DeskNeed)] = []
        var waiting = Set<UUID>()
        // Silenced on any device: the service keeps them (its replies already leave them out).
        let silenced = Set((snapshot?.silenced ?? []).filter { $0.kind != "reply" }.map(\.id))
        for session in sessions where !heldChats.contains(session.id) {
            let pending = session.pendingRequests
            guard !pending.isEmpty else { continue }
            waiting.insert(session.id)
            // One answered here hides while the session catches up; the next one shows.
            if let item = pending.first(where: { item in
                !recentlyAnswered(item.id, now: now) && !silenced.contains(item.id)
                    && !silencing.contains(DeskNeed.silenceKey(chatID: session.id, id: item.id))
            }) {
                var need = Self.need(item, in: session, model: model)
                need.waiting.task = carried?[session.id]?.id
                need.waiting.taskText = carried?[session.id]?.text
                need.waiting.goal = carried?[session.id]?.goal
                needs.append((item.timestamp ?? session.record.updatedAt, need))
            }
        }
        // The service decides which replies ask you something, as it does for the phone.
        if let replies = snapshot?.needsYou.filter({ $0.kind == "reply" }), !replies.isEmpty {
            let byID = Dictionary(sessions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            for var reply in replies {
                guard let session = byID[reply.chatID], !session.isRunning, !waiting.contains(session.id) else { continue }
                let name = CompanionMapper.heading(session)
                reply.title = name.title
                reply.subtitle = name.subtitle
                reply.place = Self.placeName(of: session, in: model)
                reply.task = carried?[session.id]?.id
                reply.taskText = carried?[session.id]?.text
                reply.goal = carried?[session.id]?.goal
                waiting.insert(session.id)
                let need = DeskNeed(waiting: reply)
                guard !silencing.contains(need.silenceKey) else { continue }
                needs.append((session.lastActivity, need))
            }
        }
        needs.sort { $0.date == $1.date ? $0.need.id.uuidString < $1.need.id.uuidString : $0.date > $1.date }
        // Only threads carrying a task (all of them from a service older than tasks).
        let working = Attention.shared.workingChats(in: model).filter { !heldChats.contains($0.id) && !waiting.contains($0.id) && (carried == nil || carried?[$0.id] != nil) }.map { session in
            let name = CompanionMapper.heading(session)
            return Companion.DeskWorking(id: session.id, title: name.title, place: Self.placeName(of: session, in: model), subtitle: name.subtitle,
                                         activity: session.lastActionSummary, since: session.record.turnStartedAt,
                                         task: carried?[session.id]?.id, taskText: carried?[session.id]?.text,
                                         goal: carried?[session.id]?.goal)
        }
        let all = Dictionary(model.sessions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let ready = (snapshot?.ready ?? []).filter { item in
            guard !completing.contains(item.id), !silencing.contains(Self.readyKey(item)) else { return false }
            guard let session = all[item.id] else { return true }
            return session.record.archivedAt == nil && !session.isRunning && !waiting.contains(session.id)
        }
        let done = (snapshot?.done ?? []).filter { item in
            !reopening.contains(item.id) && !dismissingDone.contains(item.id) && all[item.id].map { $0.record.archivedAt != nil } ?? true
        }
        let silencedNow = (snapshot?.silenced ?? []).filter { !unsilencing.contains(DeskNeed.silenceKey(chatID: $0.chatID, id: $0.id, reply: $0.kind == "reply" ? $0.text : nil)) }
        return DeskSections(needsYou: needs.map(\.need), incoming: snapshot?.incoming ?? [], working: working, ready: ready, onHold: snapshot?.onHold ?? [], done: done, silenced: silencedNow)
    }

    /// What silencing a ready session hides: the session, as its last reply says.
    static func readyKey(_ item: Companion.DeskReady) -> String { "ready|\(item.id.uuidString)|\(item.text)" }

    /// The open task each thread carries, by thread; nil from a service older than tasks.
    var openTasks: [UUID: Companion.DeskTask]? {
        guard let linked = snapshot?.linked else { return nil }
        var tasks: [UUID: Companion.DeskTask] = [:]
        for task in linked where task.completedAt == nil && !unlinking.contains(task.id) { tasks[task.chatID] = tasks[task.chatID] ?? task }
        return tasks
    }

    /// The open task a thread carries (its menu's Unlink), if the service has tasks.
    func task(of chatID: UUID) -> Companion.DeskTask? { openTasks?[chatID] }

    /// Whether the service keeps tasks (Make this a task, Link, Unlink).
    var hasTasks: Bool { snapshot?.linked != nil && !unsupported }

    /// Whether the service can put sessions on the Desk without a task (Show on the Desk).
    var canFollow: Bool { snapshot?.followed != nil && !unsupported }

    /// A session on the Desk without a task: its questions show in Needs you.
    func isFollowed(_ chatID: UUID) -> Bool { following[chatID] ?? snapshot?.followed?.contains(chatID) ?? false }

    /// Show on the Desk, or take it off: on every device.
    func setFollowed(_ chatID: UUID, _ on: Bool) async {
        following[chatID] = on
        defer { following[chatID] = nil }
        await change(["action": .string(on ? "follow" : "unfollow"), "chatID": .string(chatID.uuidString)],
                     doing: on ? "put it on the Desk" : "take it off the Desk",
                     older: "Show on the Desk works once the background service restarts with this version of Chatterbox.")
    }

    private func recentlyAnswered(_ id: UUID, now: Date) -> Bool {
        answered[id].map { now.timeIntervalSince($0) < 15 } ?? false
    }

    /// A pending approval, plan or questions card, as the Desk says it.
    static func need(_ item: DisplayItem, in session: ChatSession, model: AppModel) -> DeskNeed {
        let kind = item.kind == .questions ? "questions" : item.approvalStyle == .plan ? "plan" : "approval"
        var text = item.text
        var detail: String?
        switch kind {
        case "questions":
            let questions = item.questions ?? []
            let first = questions.first.map { $0.question.isEmpty ? $0.header : $0.question } ?? ""
            text = !first.isEmpty ? first : item.text.isEmpty ? "Has a question for you" : item.text
            if questions.count > 1 { text += " (and \(questions.count - 1) more)" }
        case "plan":
            text = item.detail.flatMap { ChatSession.firstSentence(of: $0, limit: 220) } ?? item.text
        default:
            let lines = item.detail?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            detail = lines.isEmpty ? nil : lines
            if text.isEmpty { text = "Waiting for your approval" }
        }
        // Named as the session lists name it: a project's session by its project.
        let name = CompanionMapper.heading(session)
        let waiting = Companion.DeskWaiting(id: item.id, chatID: session.id, title: name.title,
                                            place: placeName(of: session, in: model), kind: kind, text: text, subtitle: name.subtitle)
        return DeskNeed(waiting: waiting, detail: detail)
    }

    /// The session's Studio or project, if it has one (a Sidechat's or sidequest's, its parent's).
    static func placeName(of session: ChatSession, in model: AppModel) -> String? {
        func own(_ session: ChatSession) -> String? {
            if let studio = model.studio(for: session) { return studio.name }
            if session.record.projectFolder != nil { return session.projectName }
            return nil
        }
        if let place = own(session) { return place }
        if let parentID = session.record.sidechatOf ?? session.record.sidequestOf,
           let parent = model.sessions.first(where: { $0.id == parentID }) { return own(parent) }
        return session.record.sidechatProjectFolder.map { ($0 as NSString).lastPathComponent }
    }

    /// The toolbar's Desk badge.
    func badgeCount(in model: AppModel) -> Int { sections(in: model).actionCount }

    // MARK: Actions

    /// Approve or Deny, as the chat's own card does.
    func decide(_ need: DeskNeed, _ decision: DisplayItem.ApprovalState, in model: AppModel) {
        guard need.canDecide, let session = model.sessions.first(where: { $0.id == need.waiting.chatID }) else { return }
        answered[need.id] = Date()
        session.resolveApproval(need.id, decision)
    }

    /// Silence, Mark complete and Reopen can reach the service (a test's transport, or the
    /// background service).
    var canSilence: Bool { canReachService && !unsupported }

    /// Silence: off the Desk on every device, without answering it (an approval stays pending
    /// in its session). A new approval, plan or questions, or a newer reply that asks, shows again.
    func silence(_ need: DeskNeed) async {
        let key = need.silenceKey
        guard canSilence, silencing.insert(key).inserted else { return }
        defer { silencing.remove(key) }
        var body: [String: JSON] = ["action": "silence", "chatID": .string(need.waiting.chatID.uuidString), "id": .string(need.id.uuidString)]
        // A reply's id is its session's: what it asks says which reply.
        if need.waiting.kind == "reply" { body["text"] = .string(need.waiting.text) }
        do {
            load(try await send(body).decode(Companion.Desk.self))
            problem = nil
            // A few seconds to take it back; it's also listed under "silenced".
            silencedNote = need
        } catch let error where error.localizedDescription.contains("unsupported_operation") {
            // The rest of the Desk still works with an older service.
            problem = "Silence works once the background service restarts with this version of Chatterbox."
        } catch { note(error, "silence it") }
    }

    /// Unsilence (Undo, or the silenced list): back on the Desk on every device, named as it
    /// was silenced.
    func unsilence(_ item: Companion.DeskWaiting) async {
        let reply = item.kind == "reply" ? item.text : nil
        let key = DeskNeed.silenceKey(chatID: item.chatID, id: item.id, reply: reply)
        guard canSilence, unsilencing.insert(key).inserted else { return }
        defer { unsilencing.remove(key) }
        if silencedNote?.silenceKey == key { silencedNote = nil }
        var body: [String: JSON] = ["action": "unsilence", "chatID": .string(item.chatID.uuidString), "id": .string(item.id.uuidString)]
        if let reply { body["text"] = .string(reply) }
        await change(body, doing: "unsilence it", older: "Unsilence works once the background service restarts with this version of Chatterbox.")
    }

    /// Silence a session ready to mark complete: off the board on every device until something
    /// new happens in it.
    func silence(_ item: Companion.DeskReady) async {
        let key = Self.readyKey(item)
        guard canSilence, silencing.insert(key).inserted else { return }
        defer { silencing.remove(key) }
        await change(["action": "silence", "chatID": .string(item.id.uuidString), "id": .string(item.id.uuidString), "text": .string(item.text)],
                     doing: "silence it", older: "Silence works once the background service restarts with this version of Chatterbox.")
    }

    /// Mark complete: the service archives the session and lists it in Done for a week.
    func complete(_ item: Companion.DeskReady) async {
        guard canSilence, completing.insert(item.id).inserted else { return }
        defer { completing.remove(item.id) }
        await change(["action": "complete", "chatID": .string(item.id.uuidString)],
                     doing: "mark it complete", older: "Mark complete works once the background service restarts with this version of Chatterbox.")
    }

    /// Reopen: the service unarchives it, and it leaves Done.
    func reopen(_ item: Companion.DeskDone) async {
        guard canSilence, reopening.insert(item.id).inserted else { return }
        defer { reopening.remove(item.id) }
        await change(["action": "reopen", "chatID": .string(item.id.uuidString)],
                     doing: "reopen it", older: "Reopen works once the background service restarts with this version of Chatterbox.")
    }

    /// Dismiss from Done: hides the completed card from the Desk while keeping its archived session.
    func dismissDone(_ item: Companion.DeskDone) async {
        guard canSilence, dismissingDone.insert(item.id).inserted else { return }
        defer { dismissingDone.remove(item.id) }
        await change(["action": "dismissDone", "id": .string(item.id.uuidString)],
                     doing: "dismiss it", older: "Dismissing Done cards works once the background service restarts with this version of Chatterbox.")
    }

    /// Clear Done: dismisses the visible Done cards from the Desk while keeping their archived sessions.
    func clearDone(_ items: [Companion.DeskDone]) async {
        let ids = items.map(\.id).filter { !dismissingDone.contains($0) }
        guard canSilence, !ids.isEmpty else { return }
        dismissingDone.formUnion(ids)
        defer { dismissingDone.subtract(ids) }
        await change(["action": "clearDone", "ids": .array(ids.map { .string($0.uuidString) })],
                     doing: "clear Done", older: "Clearing Done works once the background service restarts with this version of Chatterbox.")
    }

    /// Make this a task: a new task, already linked to the thread, named for it (or `text`).
    func makeTask(_ chatID: UUID, text: String? = nil, goal: String? = nil) async {
        guard canSilence, tasking.insert(chatID).inserted else { return }
        defer { tasking.remove(chatID) }
        var body: [String: JSON] = ["action": "makeTask", "chatID": .string(chatID.uuidString)]
        if let text { body["text"] = .string(text) }
        if let goal = goal?.trimmingCharacters(in: .whitespacesAndNewlines), !goal.isEmpty { body["goal"] = .string(goal) }
        await change(body, doing: "make it a task", older: "Tasks work once the background service restarts with this version of Chatterbox.")
    }

    /// Put on the Desk, as a new thread is made: a task linked to it, named from its first
    /// message (or `name`), with an optional combined `goal`.
    func putOnDesk(_ chatID: UUID, name: String?, goal: String? = nil) async {
        var body: [String: JSON] = ["action": "makeTask", "chatID": .string(chatID.uuidString), "follow": true]
        if let name, !name.isEmpty { body["text"] = .string(name) }
        if let goal = goal?.trimmingCharacters(in: .whitespacesAndNewlines), !goal.isEmpty { body["goal"] = .string(goal) }
        for attempt in 0..<6 {
            do {
                load(try await send(body).decode(Companion.Desk.self))
                problem = nil
                return
            } catch where attempt < 5 && error.localizedDescription.contains("gone") {
                try? await Task.sleep(for: .milliseconds(300))
            } catch {
                note(error, "put it on the Desk")
                return
            }
        }
    }

    var canHold: Bool { snapshot?.onHold != nil }

    /// `waiting`: held because you're waiting for someone's response.
    func hold(_ task: UUID, resume: Bool = false, waiting: Bool = false) async {
        guard canHold, busy.insert(task).inserted else { return }
        defer { busy.remove(task) }
        var body: [String: JSON] = ["action": .string(resume ? "resume" : "hold"), "id": .string(task.uuidString)]
        if waiting, !resume { body["reason"] = "response" }
        await change(body,
                     doing: resume ? "resume the task" : "put it on hold",
                     older: "On hold needs the newest background service.")
    }

    /// Unlink: the task goes back to To do; its thread carries on.
    func unlink(_ task: UUID) async {
        guard canSilence, unlinking.insert(task).inserted else { return }
        defer { unlinking.remove(task) }
        await change(["action": "unlink", "id": .string(task.uuidString)], doing: "unlink it",
                     older: "Tasks work once the background service restarts with this version of Chatterbox.")
    }

    /// Link a thread to a task (a To do card's Link, or a thread's Link to a Task). With
    /// `replace`, a task the thread already carries goes back to To do; without it, that's
    /// refused and false comes back, for the caller to ask first.
    @discardableResult func link(_ task: UUID, to chatID: UUID, replace: Bool = false) async -> Bool {
        guard canSilence, !busy.contains(task) else { return false }
        busy.insert(task)
        defer { busy.remove(task) }
        var body: [String: JSON] = ["action": "link", "id": .string(task.uuidString), "chatID": .string(chatID.uuidString)]
        if replace { body["replace"] = true }
        do {
            load(try await send(body).decode(Companion.Desk.self))
            problem = nil
            return true
        } catch let error where error.localizedDescription.contains("already carries a task") {
            return false
        } catch let error where error.localizedDescription.contains("unsupported_operation") {
            problem = "Tasks work once the background service restarts with this version of Chatterbox."
        } catch { note(error, "link it") }
        return false
    }

    /// Link a thread's choices: every open thread in `place`, best matches first, each with the
    /// task it already carries.
    func allThreads(for request: Companion.DeskRequest, in place: Companion.DeskPlace) async -> [Companion.DeskThread] {
        guard canReachService, !unsupported else { return [] }
        var body: [String: JSON] = ["action": "threads", "id": .string(request.id.uuidString), "all": true]
        if let value = try? JSON.value(place) { body["place"] = value }
        return (try? await send(body).decode([Companion.DeskThread].self)) ?? []
    }

    /// Sends a change the service answers with the Desk. From an older service, `older` says
    /// so; the rest of the Desk still works.
    private func change(_ body: [String: JSON], doing: String, older: String) async {
        do {
            load(try await send(body).decode(Companion.Desk.self))
            problem = nil
        } catch let error where error.localizedDescription.contains("unsupported_operation") {
            problem = older
        } catch { note(error, doing) }
    }

    func open(_ chatID: UUID, in model: AppModel) {
        guard model.sessions.contains(where: { $0.id == chatID }) else { return }
        model.showingSettings = false
        model.selectedID = chatID
    }

    func openWorking(_ chatID: UUID, in model: AppModel) {
        if !Attention.shared.openWorkingChat(chatID, in: model) { open(chatID, in: model) }
    }

    struct GoalDraft: Identifiable {
        let id: UUID
        let title: String
        let goal: String
    }
    /// Active sheet for setting or editing a task's combined goal on the Mac Desk.
    var editingGoal: GoalDraft?

    /// The ask box: a new request from you, tagged to `place` when chosen or proposed by the Desk otherwise,
    /// with an optional combined `goal` (what done looks like together).
    @discardableResult func add(_ text: String, place: Companion.DeskPlace? = nil, goal: String? = nil) async -> Bool {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !adding else { return false }
        adding = true
        defer { adding = false }
        var body: [String: JSON] = ["action": "add", "text": .string(text), "source": "you"]
        if let place {
            body["place"] = .string(place.name)
            body["placeKind"] = .string(place.kind)
            if let id = place.id { body["placeID"] = .string(id.uuidString) }
        }
        if let goal = goal?.trimmingCharacters(in: .whitespacesAndNewlines), !goal.isEmpty {
            body["goal"] = .string(goal)
        }
        do {
            load(try await send(body).decode(Companion.Desk.self))
            problem = nil
            return true
        } catch {
            note(error, "add it to the Desk")
            return false
        }
    }

    /// Saves or clears the combined goal on an open Desk task.
    func setGoal(_ goal: String?, for taskID: UUID) async {
        guard canReachService, !unsupported else { return }
        let cleaned = goal?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        await change(["action": "setGoal", "id": .string(taskID.uuidString), "goal": .string(cleaned)],
                     doing: "update its goal",
                     older: "Task goals work once the background service restarts with this version of Chatterbox.")
    }

    /// Where a request goes: the place chosen for it, else the Desk's proposal.
    func place(for request: Companion.DeskRequest) -> Companion.DeskPlace? { chosen[request.id] ?? request.proposed }

    func choose(_ place: Companion.DeskPlace, for request: Companion.DeskRequest) {
        chosen[request.id] = place
    }

    /// Persists a Studio/project tag on an open Desk task (To do or On hold) on the background service.
    func persistPlace(_ place: Companion.DeskPlace?, for taskID: UUID) async {
        guard canReachService, !unsupported else { return }
        var body: [String: JSON] = ["action": "setPlace", "id": .string(taskID.uuidString)]
        if let place, let encoded = try? JSON.value(place) {
            body["place"] = encoded
        } else {
            body["place"] = .null
        }
        do {
            load(try await send(body).decode(Companion.Desk.self))
            problem = nil
        } catch let error where error.localizedDescription.contains("unsupported_operation") {
            // Older service: keep local `chosen` fallback without surfacing an error.
        } catch {
            note(error, "update its place")
        }
    }

    /// Start, as its step chose: the service starts a session in the place shown (its
    /// first message is the request's text), or sends the request to `continuing`, a session
    /// already there; on `settings`' agent and model when given (a session continued switches
    /// to them first). It runs in the background.
    func start(_ request: Companion.DeskRequest, continuing: Companion.DeskThread? = nil, settings: Companion.SettingsRequest? = nil, title: String? = nil) async {
        guard let place = place(for: request), !busy.contains(request.id) else { return }
        busy.insert(request.id)
        defer { busy.remove(request.id) }
        var body: [String: JSON] = ["action": "start", "id": .string(request.id.uuidString)]
        if let title { body["title"] = .string(title) }
        // The place you saw, proposed or chosen, goes with it.
        if let value = try? JSON.value(place) { body["place"] = value }
        if let continuing {
            body["continueChat"] = .string(continuing.id.uuidString)
            // Its step said so: the task it carries goes back to To do.
            if continuing.task != nil { body["replace"] = true }
        }
        if let settings {
            for (key, value) in [("agent", settings.backend), ("model", settings.model), ("effort", settings.effort), ("openModel", settings.openModel)] {
                if let value, !value.isEmpty { body[key] = .string(value) }
            }
        }
        do {
            let result = try await send(body, timeout: .seconds(60))
            problem = nil
            chosen[request.id] = nil
            if var desk = snapshot { desk.incoming.removeAll { $0.id == request.id }; snapshot = desk }
            refresh()
            // It runs in the background; the Desk stays, with a note to open it.
            if let id = Self.startedSessionID(result) { startedNote = (continuing?.title ?? place.name, id, continuing != nil) }
        } catch { note(error, "start it") }
    }

    /// Sessions already in `place` that look like the same work, best first; none from a
    /// service older than continuing.
    func threads(for request: Companion.DeskRequest, in place: Companion.DeskPlace) async -> [Companion.DeskThread] {
        guard canReachService, !unsupported else { return [] }
        var body: [String: JSON] = ["action": "threads", "id": .string(request.id.uuidString)]
        if let value = try? JSON.value(place) { body["place"] = value }
        return (try? await send(body).decode([Companion.DeskThread].self)) ?? []
    }

    /// What a new session in `place` would start with, given the picks so far, or with `chat`,
    /// what that session would run on with them (it isn't changed); nil from an older service
    /// (it starts as a new session there would).
    func options(in place: Companion.DeskPlace, picks: Companion.SettingsRequest, chat: UUID? = nil) async -> Companion.ChatOptions? {
        guard canReachService, !unsupported else { return nil }
        var body: [String: JSON] = ["action": "options"]
        if let chat { body["chat"] = .string(chat.uuidString) }
        if let value = try? JSON.value(place) { body["place"] = value }
        if let value = try? JSON.value(picks) { body["picks"] = value }
        return try? await send(body).decode(Companion.ChatOptions.self)
    }

    func ignore(_ request: Companion.DeskRequest) async {
        guard !busy.contains(request.id) else { return }
        busy.insert(request.id)
        defer { busy.remove(request.id) }
        do {
            load(try await send(["action": "ignore", "id": .string(request.id.uuidString)]).decode(Companion.Desk.self))
            problem = nil
        } catch { note(error, "ignore it") }
    }

    /// Write-back (plans/source-linked-tasks.md): an agent makes the change the card offers in
    /// its source (ClickUp, or drafts the email reply); the session it went to opens.
    func writeBack(_ task: UUID, in model: AppModel) async {
        guard busy.insert(task).inserted else { return }
        defer { busy.remove(task) }
        do {
            let detail = try await send(["action": "writeBack", "id": .string(task.uuidString)]).decode(Companion.ChatDetail.self)
            problem = nil
            open(detail.summary.id, in: model)
        } catch { note(error, "ask for that change") }
    }

    /// Sync (Shelby, 2026-12-02): asks an agent to check email and ClickUp just for this task;
    /// the session it went to opens.
    func syncTask(_ id: UUID, in model: AppModel) async {
        guard busy.insert(id).inserted else { return }
        defer { busy.remove(id) }
        do {
            let detail = try await send(["action": "sync", "id": .string(id.uuidString)]).decode(Companion.ChatDetail.self)
            problem = nil
            open(detail.summary.id, in: model)
        } catch { note(error, "sync updates for it") }
    }

    /// Move to match: the source is finished, so the thread is marked complete (archived, into Done).
    func completeChat(_ chatID: UUID) async {
        guard canSilence, completing.insert(chatID).inserted else { return }
        defer { completing.remove(chatID) }
        await change(["action": "complete", "chatID": .string(chatID.uuidString)],
                     doing: "mark it complete", older: "Mark complete works once the background service restarts with this version of Chatterbox.")
    }

    /// Done outside Chatterbox: straight to Done, no thread.
    func markDone(_ request: Companion.DeskRequest) async {
        await markDone(request.id)
    }

    func markDone(_ taskID: UUID) async {
        guard !busy.contains(taskID) else { return }
        busy.insert(taskID)
        defer { busy.remove(taskID) }
        do {
            load(try await send(["action": "markDone", "id": .string(taskID.uuidString)]).decode(Companion.Desk.self))
            problem = nil
        } catch { note(error, "mark it done") }
    }

    func loadPlaces() async {
        guard canReachService, !loadingPlaces, !unsupported else { return }
        loadingPlaces = true
        defer { loadingPlaces = false }
        do { places = try await send(["action": "places"]).decode([Companion.DeskPlace].self) }
        catch { note(error, "load the places") }
    }

    /// The places to choose from, and a loose session last when the service lists none.
    var placeOptions: [Companion.DeskPlace] {
        guard !places.contains(where: { $0.kind == "loose" }) else { return places }
        return places + [Companion.DeskPlace(kind: "loose", id: nil, name: "Loose session", detail: "Not in a Studio or project")]
    }

    /// The started session's id from start's reply: a ChatDetail (its summary's id), or
    /// just the id.
    static func startedSessionID(_ result: JSON) -> UUID? {
        let candidates: [JSON?] = [result["summary"]?["id"], result["chatID"], result["id"], result["chat"]?["id"], result]
        return candidates.lazy.compactMap { $0?.string.flatMap(UUID.init(uuidString:)) }.first
    }

    /// Opens the session once the app has it (a new one arrives with the next list update).
    func openWhenListed(_ id: UUID, in model: AppModel, timeout: Duration = .seconds(15)) async {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while !model.sessions.contains(where: { $0.id == id }), clock.now < deadline {
            try? await Task.sleep(for: .milliseconds(150))
        }
        open(id, in: model)
    }
}

extension AppModel {
    /// Home is open on the Desk.
    var showingDesk: Bool { showingHome && StudioSelection.saved == .desk }

    /// The toolbar's Desk button and Go > Desk (⌘0).
    func showDesk() {
        StudioSelection.save(.desk)
        showingSettings = false
        showingHome = true
    }

    /// Home on its Studios page rather than the Desk (Command Center's Studios button).
    func showStudiosOverview() {
        if StudioSelection.saved == .desk { StudioSelection.save(.pinned) }
        showingHome = true
    }
}

/// How the Desk words and marks things.
enum DeskText {
    static func icon(kind: String) -> String {
        switch kind {
        case "plan": "list.bullet.clipboard"
        case "questions": "questionmark.bubble.fill"
        case "reply": "text.bubble.fill"
        default: "hand.raised.fill"
        }
    }

    /// One word per kind, as the phone and the session's cards say it.
    static func label(kind: String) -> String {
        switch kind {
        case "plan": "Plan"
        case "questions", "reply": "Question"
        default: "Permission"
        }
    }

    /// Where a waiting session is, as its approval card says it everywhere: "USA Archery ›
    /// Deploy the site", or "Chatterbox › Mac Desk page" for a project's session.
    static func context(title: String, place: String?, subtitle: String?) -> String {
        [place.flatMap { $0 == title ? nil : $0 }, title, subtitle].compactMap { $0 }.joined(separator: " \u{203A} ")
    }

    @MainActor static func context(of session: ChatSession, in model: AppModel) -> String {
        let name = CompanionMapper.heading(session)
        return context(title: name.title, place: DeskModel.placeName(of: session, in: model), subtitle: name.subtitle)
    }

    static func icon(place: Companion.DeskPlace) -> String {
        switch place.kind {
        case "studio": "paintpalette"
        case "project": "folder"
        default: "bubble.left"
        }
    }

    /// "From Claude · 5m", "From you · 1m".
    static func origin(_ request: Companion.DeskRequest, now: Date = Date()) -> String {
        let source = request.source == "you" ? "you" : request.source.prefix(1).uppercased() + request.source.dropFirst()
        let age = ShortAge.string(since: request.createdAt, now: now)
        return age.isEmpty ? "From \(source)" : "From \(source) · \(age)"
    }

    /// "5m ago", "just now".
    static func ago(_ date: Date, now: Date = Date()) -> String {
        let age = ShortAge.string(since: date, now: now)
        return age.isEmpty || age == "now" ? "just now" : "\(age) ago"
    }

    /// A place's instructions or brief, as a line or two of plain text.
    static func detailLine(_ text: String?) -> String? {
        guard let text else { return nil }
        var inCode = false
        let lines = text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { line in
            if line.hasPrefix("```") { inCode.toggle(); return false }
            return !inCode && !line.isEmpty && !line.hasPrefix("#") && !line.hasPrefix("|") && !line.hasPrefix(">") && line != "---"
        }
        var line = lines.prefix(3).map { $0.replacingOccurrences(of: #"^([-*+]|\d+[.)])\s+"#, with: "", options: .regularExpression) }
            .joined(separator: " ")
        line = line.replacingOccurrences(of: #"\[([^\]]+)\]\([^)]+\)"#, with: "$1", options: .regularExpression)
        for mark in ["**", "__", "`"] { line = line.replacingOccurrences(of: mark, with: "") }
        guard !line.isEmpty else { return nil }
        return line.count > 200 ? String(line.prefix(199)).trimmingCharacters(in: .whitespaces) + "\u{2026}" : line
    }

    static func matches(_ place: Companion.DeskPlace, _ filter: String) -> Bool {
        let needle = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        return needle.isEmpty || place.name.localizedCaseInsensitiveContains(needle) || (place.detail ?? "").localizedCaseInsensitiveContains(needle)
    }
}

#if DEBUG
/// For tests: where the Desk's rows and buttons are, by "kind:id".
@MainActor enum DeskDebug {
    static var frames: [String: CGRect] = [:]
}
#endif

private extension View {
    func deskFrame(_ key: String) -> some View {
        #if DEBUG
        return onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { DeskDebug.frames[key] = $0 }
        #else
        return self
        #endif
    }
}

// MARK: - The page

/// The Desk as a board: To do · Working · Needs you · Review · Done, side by
/// side at a fixed width, each scrolling on its own; the board scrolls sideways when they don't
/// all fit (shown at Needs you when something does).
struct DeskView: View {
    @Environment(AppModel.self) private var model
    var desk: DeskModel = .shared
    @State private var ask = ""
    @State private var askGoal = ""
    @State private var showingAskGoal = false
    @State private var askPlace: Companion.DeskPlace?
    @State private var pickingAskPlace = false
    @State private var tagFilter: Companion.DeskTagFilter = .all
    @State private var showingAgents = false
    @State private var creatingAgentForPlace: Companion.DeskPlace?
    @State private var editingAgent: Companion.DeskAgent?
    @State private var managingAutomationsFor: Companion.DeskAgent?
    @AppStorage(DeskColumnFolds.key) private var columnFolds = ""
    /// The board has been scrolled to Needs you once.
    @State private var showedNeedsYou = false

    /// A column's width.
    static let columnWidth: CGFloat = 320
    static let collapsedColumnWidth: CGFloat = 46

    /// Known Studios & projects from the service (falling back to the Mac's own list before places load).
    private var knownPlaces: [Companion.DeskPlace] {
        if !desk.places.isEmpty { return desk.places }
        let studios = model.activeStudios.map { Companion.DeskPlace(kind: "studio", id: $0.id, name: $0.name, detail: $0.trimmedInstructions) }
        let projects = model.activeSessions
            .filter { $0.record.agentID == nil && $0.record.projectFolder != nil && $0.record.worktreeOf == nil && $0.record.sidechatOf == nil && $0.record.workOf == nil && $0.record.sidequestOf == nil && $0.record.automationID == nil }
            .map { Companion.DeskPlace(kind: "project", id: $0.id, name: $0.projectName, detail: $0.record.brief) }
        return studios + projects
    }

    /// Tag applied when submitting from the ask box: explicit pick, else the active filter's Studio/project.
    private var effectiveAskPlace: Companion.DeskPlace? {
        if let askPlace { return askPlace }
        if case .place(let name) = tagFilter {
            return knownPlaces.first { $0.kind != "loose" && $0.name.caseInsensitiveCompare(name) == .orderedSame }
                ?? Companion.DeskPlace(kind: "studio", id: nil, name: name, detail: nil)
        }
        return nil
    }

    var body: some View {
        let allSections = desk.sections(in: model)
        let tagsInfo = allSections.tagSummaries(knownPlaces: knownPlaces, placeForRequest: desk.place(for:))
        let sections = allSections.filtered(by: tagFilter, placeForRequest: desk.place(for:))
        // Shared out among the scopes on the Desk, so no two of them match.
        let scopeColors = DeskScopeColor.assign(tagsInfo.tags.map(\.name))
        VStack(spacing: 0) {
            header(sections, tagsInfo: tagsInfo).padding(.horizontal, 28).padding(.top, 24).padding(.bottom, 16)
            Divider()
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    HStack(alignment: .top, spacing: 14) {
                        ForEach(DeskSections.Section.allCases.filter { $0 != .waiting || desk.canHold }) { section in
                            column(section, sections).id(section)
                        }
                    }
                    .padding(20)
                    .frame(maxHeight: .infinity, alignment: .top)
                }
                .onChange(of: sections.needsYou.isEmpty, initial: true) { _, empty in
                    guard !empty, !showedNeedsYou else { return }
                    showedNeedsYou = true
                    proxy.scrollTo(DeskSections.Section.active, anchor: .center)
                }
            }
        }
        .environment(\.deskScopeColors, scopeColors)
        .onAppear { desk.appeared() }
        .onDisappear { desk.disappeared() }
        .sheet(item: Binding(get: { desk.editingGoal }, set: { desk.editingGoal = $0 })) { draft in
            DeskGoalEditorSheet(title: draft.title, initial: draft.goal) { updated in
                Task { await desk.setGoal(updated, for: draft.id) }
            }
        }
        .sheet(isPresented: $showingAgents) {
            DeskAgentsSheet(
                desk: desk,
                places: knownPlaces,
                onOpenChat: { sessionID in
                    showingAgents = false
                    Task { await desk.openWhenListed(sessionID, in: model) }
                },
                onOpenAutomations: { agent in
                    showingAgents = false
                    managingAutomationsFor = agent
                }
            )
            .environment(model)
        }
        .sheet(item: $creatingAgentForPlace) { place in
            DeskAgentEditorSheet(existing: nil, initialPlace: place, places: knownPlaces, desk: desk)
                .environment(model)
        }
        .sheet(item: $editingAgent) { agent in
            DeskAgentEditorSheet(existing: agent, initialPlace: nil, places: knownPlaces, desk: desk)
                .environment(model)
        }
        .sheet(item: $managingAutomationsFor) { agent in
            AutomationsSheet(projectFolder: nil, projectName: agent.name, agent: agent)
                .environment(model)
        }
        .accessibilityLabel("Desk, \(sections.summary)")
    }

    private func header(_ sections: DeskSections, tagsInfo: (tags: [DeskSections.TagSummary], untaggedOpen: Int, untaggedTotal: Int, totalOpen: Int)) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text("Desk").font(.largeTitle.weight(.bold)).lineLimit(1)
                Text(sections.summary).font(.title3).foregroundStyle(Color.metadata).lineLimit(1)
                    .deskFrame("summary")
                Spacer()
                let agentCount = desk.agents.count
                let anyAgentRunning = desk.agents.contains { $0.isRunning == true || desk.runningAgents.contains($0.id) }
                Button { model.showView(.agents) } label: {
                    HStack(spacing: 6) {
                        if anyAgentRunning {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "person.2")
                        }
                        Text(agentCount > 0 ? "Agents (\(agentCount))" : "Agents")
                    }
                }
                .help("Open Agents view (⌘5)")
                .deskFrame("agentsButton")
                Button { Task { await desk.checkSources() } } label: {
                    HStack(spacing: 6) {
                        if desk.checkingSources || desk.snapshot?.sourcePull?.isRunning == true { ProgressView().controlSize(.small) }
                        else { Image(systemName: "arrow.clockwise") }
                        Text(desk.snapshot?.sourcePull?.isRunning == true ? "Checking…" : desk.snapshot?.watch != nil ? "Check now" : "Check for updates")
                    }
                }
                .disabled(desk.checkingSources || desk.snapshot?.sourcePull?.isRunning == true)
                .deskFrame("checkSources")
            }
            askField.frame(maxWidth: 760, alignment: .leading)
            if !tagsInfo.tags.isEmpty || tagsInfo.untaggedTotal > 0 || tagFilter != .all {
                filterBar(tagsInfo)
            }
            if case .place(let activeName) = tagFilter {
                filteredAgentStrip(for: activeName)
            }
            if let watch = desk.snapshot?.watch {
                // The always-on Desk: what it watches, when it last looked, any problem.
                let problem = watch.sources.first { $0.problem != nil }
                let checked = watch.sources.compactMap(\.lastChecked).max()
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Circle().fill(problem == nil ? Color.green : Color.orange).frame(width: 7, height: 7)
                        Text("Watching " + watch.sources.map(\.name).joined(separator: " · ")
                             + (checked.map { " · checked " + $0.formatted(.relative(presentation: .named)) } ?? ""))
                    }
                    if let problem { Text("\(problem.name): \(problem.problem ?? "")").foregroundStyle(.orange) }
                    Text(DeskWatchText.detail(watch)).foregroundStyle(Color.metadata)
                }
                .font(.callout).lineLimit(2).deskFrame("deskWatch")
            } else if let pull = desk.snapshot?.sourcePull {
                Group {
                    if !pull.isRunning, let problem = pull.problem {
                        Text(problem)
                    } else if !pull.isRunning, let result = pull.result, result.complete {
                        Text("Checked \(result.finishedAt.formatted(.relative(presentation: .numeric))) · \(result.summary)")
                    } else if let date = pull.lastRequestedAt {
                        Text("Last requested \(date.formatted(.relative(presentation: .numeric)))")
                    }
                }.font(.callout).foregroundStyle(Color.metadata).lineLimit(3).deskFrame("sourcePullStatus")
            }
            if let started = desk.startedNote {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    Text("\(started.continued ? "Continued" : "Started") in \(started.name)").lineLimit(1)
                    Button("Open") { Task { await desk.openWhenListed(started.chat, in: model) }; desk.startedNote = nil }
                        .buttonStyle(.link)
                    Button { desk.startedNote = nil } label: { Image(systemName: "xmark") }
                        .buttonStyle(.borderless).help("Dismiss").accessibilityLabel("Dismiss")
                }
                .font(.callout)
                .deskFrame("startedNote")
                .task(id: started.chat) { try? await Task.sleep(for: .seconds(8)); if desk.startedNote?.chat == started.chat { desk.startedNote = nil } }
            }
            // Silenced: a few seconds to take it back.
            if let silenced = desk.silencedNote {
                HStack(spacing: 8) {
                    Image(systemName: "bell.slash.fill").foregroundStyle(.indigo)
                    Text("Silenced \(DeskText.context(title: silenced.waiting.title, place: silenced.waiting.place, subtitle: silenced.waiting.subtitle))").lineLimit(1)
                    Button("Undo") { Task { await desk.unsilence(silenced.waiting) } }
                        .buttonStyle(.link)
                        .deskFrame("undoSilence")
                    Button { desk.silencedNote = nil } label: { Image(systemName: "xmark") }
                        .buttonStyle(.borderless).help("Dismiss").accessibilityLabel("Dismiss")
                }
                .font(.callout)
                .deskFrame("silencedNote")
                .task(id: silenced.silenceKey) {
                    try? await Task.sleep(for: .seconds(8))
                    if desk.silencedNote?.silenceKey == silenced.silenceKey { desk.silencedNote = nil }
                }
            }
            if let problem = desk.problem {
                HStack(spacing: 6) {
                    Image(systemName: desk.unsupported ? "info.circle" : "exclamationmark.triangle")
                    Text(problem).lineLimit(2)
                    Button { desk.problem = nil } label: { Image(systemName: "xmark") }
                        .buttonStyle(.borderless).help("Dismiss").accessibilityLabel("Dismiss")
                }
                .font(.caption).foregroundStyle(desk.unsupported ? Color.secondary : Color.orange)
            }
        }
    }

    private var askField: some View {
        let selectedPlace = effectiveAskPlace
        let hasGoal = !askGoal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "plus.bubble").foregroundStyle(Color.metadata)
                TextField("What needs doing?", text: $ask).textFieldStyle(.plain)
                    .onSubmit(submit)
                    .disabled(desk.adding)
                    .accessibilityLabel("What needs doing?")
                Button {
                    withAnimation(.easeOut(duration: 0.15)) { showingAskGoal.toggle() }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "target")
                            .font(.caption)
                        Text(hasGoal ? "Goal set" : "Goal")
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                    }
                    .foregroundStyle((showingAskGoal || hasGoal) ? Color.accentColor : Color.secondary)
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(
                        Capsule().fill((showingAskGoal || hasGoal) ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.06))
                    )
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(desk.adding)
                .help("Define our combined goal for this task (what done looks like together — waits in To do instead of auto-starting).")
                .deskFrame("askGoalToggle")
                Button { pickingAskPlace = true } label: {
                    HStack(spacing: 4) {
                        Image(systemName: selectedPlace.map(DeskText.icon(place:)) ?? "tag")
                            .font(.caption)
                        Text(selectedPlace?.name ?? "Tag")
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(Color.metadata)
                    }
                    .foregroundStyle(selectedPlace != nil ? Color.accentColor : Color.secondary)
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(
                        Capsule().fill(selectedPlace != nil ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.06))
                    )
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(desk.adding)
                .help(selectedPlace.map { "Tagged to \($0.name). Click to change Studio or project." } ?? "Tag to a Studio or project (or let the Desk suggest one)")
                .popover(isPresented: $pickingAskPlace, arrowEdge: .bottom) {
                    DeskAskPlacePicker(current: selectedPlace, desk: desk, fallbackPlaces: knownPlaces) { picked in
                        askPlace = picked
                        pickingAskPlace = false
                    }
                }
                .deskFrame("askPlace")
                if desk.adding {
                    ProgressView().controlSize(.small)
                } else if !ask.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Button("Add to Desk", action: submit).controlSize(.small)
                }
            }
            if showingAskGoal || hasGoal {
                Divider().opacity(0.5)
                HStack(spacing: 8) {
                    Image(systemName: "target").foregroundStyle(Color.accentColor)
                    TextField("Our goal (optional — what does done look like together?)", text: $askGoal)
                        .textFieldStyle(.plain)
                        .font(.callout)
                        .onSubmit(submit)
                        .disabled(desk.adding)
                        .accessibilityLabel("Combined goal")
                        .deskFrame("askGoal")
                    if hasGoal || showingAskGoal {
                        Button {
                            askGoal = ""
                            withAnimation(.easeOut(duration: 0.15)) { showingAskGoal = false }
                        } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(Color.metadata)
                        }
                        .buttonStyle(.plain)
                        .help("Clear goal")
                    }
                }
            }
        }
        .padding(9).background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 8))
        .help("Type what needs doing, optionally define our combined goal, and tag it to a Studio or project.")
        .deskFrame("ask")
    }

    private func filterBar(_ info: (tags: [DeskSections.TagSummary], untaggedOpen: Int, untaggedTotal: Int, totalOpen: Int)) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                filterChip(title: "All", icon: nil, count: info.totalOpen, filter: .all, key: "all")
                let colors = DeskScopeColor.assign(info.tags.map(\.name))
                ForEach(info.tags) { tag in
                    let icon = tag.kind == "studio" ? "paintpalette" : tag.kind == "project" ? "folder" : "tag"
                    filterChip(title: tag.name, icon: icon, count: tag.openCount, filter: .place(tag.name), key: tag.name.lowercased(),
                               tint: DeskScopeColor.color(tag.name, in: colors))
                }
                if case .place(let activeName) = tagFilter,
                   !info.tags.contains(where: { $0.name.caseInsensitiveCompare(activeName) == .orderedSame }) {
                    filterChip(title: activeName, icon: "tag", count: 0, filter: .place(activeName), key: activeName.lowercased())
                }
                if info.untaggedTotal > 0 || tagFilter == .untagged {
                    filterChip(title: "Untagged", icon: "tag.slash", count: info.untaggedOpen, filter: .untagged, key: "untagged")
                }
            }
            .padding(.vertical, 1)
        }
        .deskFrame("tagFilterBar")
    }

    /// `tint`: a scope's own color (DeskScopeColor), the same as its tag on the cards.
    private func filterChip(title: String, icon: String?, count: Int, filter: Companion.DeskTagFilter, key: String, tint: Color? = nil) -> some View {
        let selected = tagFilter == filter
        return Button {
            withAnimation(.easeOut(duration: 0.16)) {
                tagFilter = (selected && filter != .all) ? .all : filter
                askPlace = nil
            }
        } label: {
            HStack(spacing: 5) {
                if let icon {
                    Image(systemName: icon)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(selected ? Color.white : tint ?? Color.primary)
                }
                Text(title)
                    .font(.caption.weight(selected ? .semibold : .medium))
                    .lineLimit(1)
                if count > 0 {
                    Text("\(count)")
                        .font(.caption2.weight(.semibold).monospacedDigit())
                        .foregroundStyle(selected ? Color.white.opacity(0.9) : Color.metadata)
                }
            }
            .foregroundStyle(selected ? Color.white : Color.primary)
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(Capsule().fill(selected ? (tint ?? Color.accentColor) : (tint?.opacity(0.14) ?? Color.primary.opacity(0.065))))
            .overlay(Capsule().strokeBorder(selected ? Color.clear : (tint?.opacity(0.3) ?? Color.primary.opacity(0.08)), lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityLabel(count > 0 ? "\(title), \(count)" : title)
        .deskFrame("filter:" + key)
    }

    @ViewBuilder
    private func filteredAgentStrip(for placeName: String) -> some View {
        let matchedPlace = knownPlaces.first { $0.kind != "loose" && $0.name.caseInsensitiveCompare(placeName) == .orderedSame }
        let matched = desk.agents.first { agent in
            if agent.scopeLabel.caseInsensitiveCompare(placeName) == .orderedSame { return true }
            if let matchedPlace, let id = matchedPlace.id?.uuidString, agent.scopeKind == "studio", agent.scopeID == id { return true }
            return false
        }
        if let agent = matched {
            let running = agent.isRunning == true || desk.runningAgents.contains(agent.id)
            HStack(spacing: 10) {
                DeskAgentAvatar(agent: agent, size: 28)
                Text(agent.name)
                    .font(.callout.weight(.semibold))
                if let checked = agent.lastCheckedAt {
                    Text("Checked \(DeskText.ago(checked))" + (agent.lastSummary.map { " (\($0))" } ?? ""))
                        .font(.caption).foregroundStyle(Color.metadata)
                } else {
                    Text("Ready · \(agent.automationCount ?? 0) automation\((agent.automationCount ?? 0) == 1 ? "" : "s")")
                        .font(.caption).foregroundStyle(Color.metadata)
                }
                Spacer(minLength: 8)
                Button {
                    Task { await desk.runAgent(agent.id) }
                } label: {
                    HStack(spacing: 4) {
                        if running { ProgressView().controlSize(.mini) }
                        else { Image(systemName: "arrow.clockwise") }
                        Text(running ? "Checking…" : "Check now")
                    }
                }
                .controlSize(.small)
                .disabled(running)
                Button("Automations") { managingAutomationsFor = agent }
                    .controlSize(.small)
                Button("Chat") { Task { await desk.openWhenListed(agent.sessionID, in: model) } }
                    .controlSize(.small)
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.045)))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.08), lineWidth: 1))
            .deskFrame("filteredAgentStrip")
        } else {
            HStack(spacing: 8) {
                Button {
                    creatingAgentForPlace = matchedPlace ?? Companion.DeskPlace(kind: "studio", id: nil, name: placeName, detail: nil)
                } label: {
                    Label("Add an Agent for \(placeName)…", systemImage: "person.badge.plus")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .foregroundStyle(Color.metadata)
                Spacer()
            }
        }
    }

    private func submit() {
        let text = ask
        let goal = askGoal
        let place = effectiveAskPlace
        Task {
            if await desk.add(text, place: place, goal: goal), ask == text {
                ask = ""
                askGoal = ""
                showingAskGoal = false
            }
        }
    }

    /// A column, or its narrow strip when collapsed: an empty column closes by itself, and any
    /// column can be closed or opened by hand (DeskColumnFolds).
    @ViewBuilder private func column(_ section: DeskSections.Section, _ sections: DeskSections) -> some View {
        let count = sections.count(section)
        if DeskColumnFolds.isCollapsed(section.key, count: count, in: columnFolds) {
            collapsedColumn(section, count: count, urgent: section == .active && !sections.needsYou.isEmpty)
        } else {
            openColumn(section, sections)
        }
    }

    /// Working's count is marked while something in it waits on you.
    private func countPill(_ section: DeskSections.Section, count: Int, urgent: Bool = false) -> some View {
        return Text("\(count)").font(.caption.weight(.semibold).monospacedDigit())
            .foregroundStyle(urgent ? Color(nsColor: .windowBackgroundColor) : Color.metadata)
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(Capsule().fill(urgent ? Color.attention : Color.primary.opacity(0.08)))
            .deskFrame("count:" + section.key)
    }

    /// A collapsed column: its count, and its name down the side. A click opens it.
    private func collapsedColumn(_ section: DeskSections.Section, count: Int, urgent: Bool = false) -> some View {
        Button {
            withAnimation(.easeOut(duration: 0.18)) { columnFolds = DeskColumnFolds.toggled(section.key, count: count, in: columnFolds) }
        } label: {
            VStack(spacing: 10) {
                countPill(section, count: count, urgent: urgent)
                Text(section.rawValue).font(.subheadline.weight(.semibold)).foregroundStyle(count == 0 ? Color.metadata : Color.primary)
                    .lineLimit(1).fixedSize()
                    .rotationEffect(.degrees(90))
                    .frame(width: 20, height: 110)
                Spacer(minLength: 0)
            }
            .padding(.top, 12)
            .frame(width: Self.collapsedColumnWidth)
            .frame(maxHeight: .infinity, alignment: .top)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.primary.opacity(0.035)))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.07)))
        .help(count == 0 ? "\(section.rawValue): \(section.empty) Click to open the column." : "Open \(section.rawValue) (\(count))")
        .accessibilityLabel("\(section.rawValue), \(count), collapsed")
        .accessibilityHint("Opens the column")
        .deskFrame("collapsed:" + section.key)
        .deskFrame("section:" + section.key)
    }

    /// One column: its name and count, then its cards (or one quiet line), scrolling on its own.
    private func openColumn(_ section: DeskSections.Section, _ sections: DeskSections) -> some View {
        let count = sections.count(section)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(section.rawValue).font(.headline).lineLimit(1)
                countPill(section, count: count, urgent: section == .active && !sections.needsYou.isEmpty)
                Spacer(minLength: 0)
                if section == .done, count > 0, desk.canSilence {
                    Button("Clear") { Task { await desk.clearDone(sections.done) } }
                        .buttonStyle(.borderless)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Color.metadata)
                        .help(tagFilter == .all ? "Dismiss all cards from Done — keeps archived sessions" : "Dismiss visible \(tagFilter.title) cards from Done — keeps archived sessions")
                        .accessibilityLabel("Clear Done")
                        .deskFrame("clearDone")
                }
                Button {
                    withAnimation(.easeOut(duration: 0.18)) { columnFolds = DeskColumnFolds.toggled(section.key, count: count, in: columnFolds) }
                } label: { Image(systemName: "chevron.left.to.line").font(.caption.weight(.semibold)) }
                    .buttonStyle(.borderless).foregroundStyle(Color.metadata)
                    .help("Collapse this column")
                    .accessibilityLabel("Collapse \(section.rawValue)")
                    .deskFrame("collapse:" + section.key)
            }
            .padding(.horizontal, 14).padding(.top, 12).padding(.bottom, 10)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if count == 0 {
                        Text(tagFilter == .all ? section.empty : "No \(tagFilter.title) tasks here.").font(.callout).foregroundStyle(Color.metadata)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 4).padding(.vertical, 6)
                            .deskFrame("empty:" + section.key)
                    }
                    cards(section, sections)
                }
                .padding(.horizontal, 10).padding(.bottom, 12)
                .animation(.easeOut(duration: 0.2), value: ids(section, sections))
            }
            .scrollIndicators(.automatic)
        }
        .frame(width: Self.columnWidth)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.primary.opacity(0.035)))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.07)))
        .deskFrame("section:" + section.key)
    }

    @ViewBuilder private func cards(_ section: DeskSections.Section, _ sections: DeskSections) -> some View {
        switch section {
        case .todo: ForEach(sections.incoming) { DeskRequestRow(request: $0, desk: desk) }
        case .active:
            // Needs you first, then actively streaming, then open ongoing tasks.
            ForEach(sections.needsYou) { DeskNeedRow(need: $0, desk: desk) }
            ForEach(sections.working) { DeskWorkingCard(item: $0, desk: desk) }
            ForEach(sections.ready) { DeskReadyRow(item: $0, desk: desk) }
            if !sections.silenced.isEmpty { DeskSilencedRows(items: sections.silenced, desk: desk) }
        case .waiting: ForEach(sections.onHold) { DeskHeldRow(item: $0, desk: desk) }
        case .done: ForEach(sections.done) { DeskDoneRow(item: $0, desk: desk) }
        }
    }

    private func ids(_ section: DeskSections.Section, _ sections: DeskSections) -> [UUID] {
        switch section {
        case .todo: sections.incoming.map(\.id)
        case .active: sections.needsYou.map(\.id) + sections.working.map(\.id) + sections.ready.map(\.id)
        case .waiting: sections.onHold.map(\.id)
        case .done: sections.done.map(\.id)
        }
    }
}

/// A card on the board: a raised fill with a hairline, or the colour it's marked with.
private extension View {
    func deskCard(fill: Color = Color(nsColor: .controlBackgroundColor), stroke: Color = Color.primary.opacity(0.1), width: CGFloat = 1) -> some View {
        padding(12)
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .background(RoundedRectangle(cornerRadius: 10).fill(fill))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(stroke, lineWidth: width))
    }
}

// MARK: - Needs you

/// A session waiting on you. An approval or plan is the one approval card (ApprovalPanel):
/// Allow, Allow for Session or Deny right here. Questions and a reply that asks: Open. The bell
/// silences it (with Undo); the square opens its session.
private struct DeskNeedRow: View {
    @Environment(AppModel.self) private var model
    let need: DeskNeed
    let desk: DeskModel
    @State private var hovered = false

    private var waiting: Companion.DeskWaiting { need.waiting }
    /// Where it is shows as the tag above, so the title line names only the session (its own
    /// subtitle when the session is the project itself, named as the tag is).
    private var context: String {
        if let place = waiting.place, place == waiting.title, let subtitle = waiting.subtitle { return subtitle }
        return DeskText.context(title: waiting.title, place: nil, subtitle: waiting.subtitle)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let place = waiting.place { DeskScopeTag(name: place) }
            if need.canDecide {
                ApprovalPanel(context: context, ask: waiting.text, command: need.detail, isPlan: waiting.kind == "plan",
                              frame: { name, rect in
                                  #if DEBUG
                                  DeskDebug.frames["\(name):\(need.id)"] = rect
                                  #endif
                              }) { desk.decide(need, $0, in: model) }
            } else {
                Label(DeskText.label(kind: waiting.kind), systemImage: DeskText.icon(kind: waiting.kind))
                    .font(.caption.weight(.semibold)).foregroundStyle(Color.attention)
                Text(context).font(.headline).lineLimit(2)
                Text(waiting.text).font(.callout).lineLimit(4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: 8) {
                    Button("Open") { desk.open(waiting.chatID, in: model) }
                        .help(waiting.kind == "questions" ? "Answer in the session" : "Reply in the session")
                        .deskFrame("open:\(need.id)")
                }
                .padding(.top, 4)
            }
            DeskTaskLine(chatID: waiting.chatID, task: waiting.task, text: waiting.taskText, desk: desk)
            if let goal = waiting.goal, !goal.isEmpty {
                DeskGoalLine(goal: goal, edit: waiting.task.map { id in { desk.editingGoal = .init(id: id, title: waiting.taskText ?? waiting.title, goal: goal) } })
                    .deskFrame("goal:\(need.id)")
            }
            if waiting.autoStarted == true { DeskAutoStartedTag().deskFrame("auto:\(need.id)") }
            DeskSourceLine(id: waiting.task ?? waiting.chatID, origin: waiting.origin, check: waiting.check, matchLabel: "Mark complete",
                           match: { Task { await desk.completeChat(waiting.chatID) } },
                           writeBack: waiting.task.map { task in { Task { await desk.writeBack(task, in: model) } } })
        }
        .deskCard(fill: Color.attention.opacity(hovered ? 0.08 : 0.045), stroke: Color.attention.opacity(0.8), width: 1.5)
        .overlay(alignment: .topTrailing) {
            HStack(spacing: 10) {
                if desk.canSilence { silenceButton }
                if need.canDecide {
                    Button { desk.open(waiting.chatID, in: model) } label: { Image(systemName: "arrow.up.forward.square") }
                        .buttonStyle(.borderless).foregroundStyle(Color.metadata)
                        .help("Open the session").accessibilityLabel("Open \(waiting.title)")
                        .deskFrame("open:\(need.id)")
                }
            }
            .padding(12)
        }
        .onHover { hovered = $0 }
        .contextMenu {
            Button("Open Session") { desk.open(waiting.chatID, in: model) }
            Button("Sync Updates", systemImage: "arrow.triangle.2.circlepath") { Task { await desk.syncTask(waiting.task ?? waiting.chatID, in: model) } }
            DeskTaskMenuItems(chatID: waiting.chatID, task: waiting.task, taskTitle: waiting.taskText ?? waiting.title, goal: waiting.goal, desk: desk)
            if desk.canSilence {
                Divider()
                Button("Silence", systemImage: "bell.slash") { Task { await desk.silence(need) } }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(context), \(DeskText.label(kind: waiting.kind)): \(waiting.text)")
        .accessibilityAction(named: "Silence") { Task { await desk.silence(need) } }
        .deskFrame("needs:\(need.id)")
    }

    /// Off the Desk without answering it; it shows again when something new waits.
    private var silenceButton: some View {
        Button { Task { await desk.silence(need) } } label: { Image(systemName: "bell.slash") }
            .buttonStyle(.borderless)
            .foregroundStyle(Color.metadata)
            .help(need.canDecide
                  ? "Silence: take this off the Desk on every device without answering it. It stays waiting in the session."
                  : "Silence: take this off the Desk on every device. A new question from this session shows again.")
            .accessibilityLabel("Silence")
            .deskFrame("silence:\(need.id)")
    }
}

/// The foot of Needs you: what was silenced (on any device), folded into one quiet row ("2
/// silenced"); opened, each with Unsilence, which puts it back on the Desk everywhere.
private struct DeskSilencedRows: View {
    let items: [Companion.DeskWaiting]
    let desk: DeskModel
    @State private var open = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button { withAnimation(.easeOut(duration: 0.15)) { open.toggle() } } label: {
                HStack(spacing: 6) {
                    Image(systemName: "bell.slash")
                    Text("\(items.count) silenced")
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.right").font(.caption.weight(.semibold)).rotationEffect(.degrees(open ? 90 : 0))
                }
                .font(.callout.weight(.medium)).foregroundStyle(Color.metadata)
                .padding(.horizontal, 12).padding(.vertical, 9)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Taken off the Desk, still waiting in their sessions")
            .accessibilityValue(open ? "Shown" : "Hidden")
            .deskFrame("silencedRow")
            if open {
                ForEach(items) { item in
                    Divider().padding(.leading, 12)
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(DeskText.context(title: item.title, place: item.place, subtitle: item.subtitle)).font(.callout.weight(.medium)).lineLimit(1)
                            Text("\(DeskText.label(kind: item.kind)): \(item.text)").font(.caption).foregroundStyle(Color.metadata).lineLimit(2)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        Button("Unsilence") { Task { await desk.unsilence(item) } }
                            .controlSize(.small)
                            .help("Put it back on the Desk, on every device")
                            .deskFrame("unsilence:\(item.id)")
                    }
                    .padding(.horizontal, 12).padding(.vertical, 7)
                }
            }
        }
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.03)))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.08)))
        .padding(.top, 4)
    }
}

/// A session's Studio or project, quietly.
// MARK: - To do

private struct DeskRequestRow: View {
    @Environment(AppModel.self) private var model
    let request: Companion.DeskRequest
    let desk: DeskModel
    @State private var choosing = false
    @State private var starting = false
    @State private var linking = false
    @State private var expanded = false

    private var ageText: String {
        let age = ShortAge.string(since: request.createdAt)
        let prefix = request.agentName != nil || request.suggested == true ? "Agent" : nil
        return [prefix, age.isEmpty ? "now" : age].compactMap { $0 }.joined(separator: " \u{00B7} ")
    }

    var body: some View {
        let place = desk.place(for: request)
        let busy = desk.busy.contains(request.id)
        let note = request.note?.trimmingCharacters(in: .whitespacesAndNewlines)
        let goal = request.goal?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasNote = note.map { !$0.isEmpty } ?? false
        let hasGoal = goal.map { !$0.isEmpty } ?? false
        VStack(alignment: .leading, spacing: 8) {
            // Top row: scope/place picker on the left, quiet age on the right.
            HStack(spacing: 8) {
                Button { choosing = true } label: { DeskPlaceChip(place: place) }
                    .buttonStyle(.plain)
                    .help(place == nil ? "Nothing clearly fits: choose where this goes" : "Where it starts. Click to choose another place.")
                    .popover(isPresented: $choosing, arrowEdge: .bottom) {
                        DeskPlacePicker(request: request, desk: desk) { choosing = false }
                    }
                    .deskFrame("chip:\(request.id)")
                Spacer(minLength: 4)
                Text(ageText)
                    .font(.caption)
                    .foregroundStyle(Color.metadata)
                    .lineLimit(1)
                    .help(DeskText.origin(request))
            }
            Text(request.text).font(.body.weight(.medium)).lineLimit(4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
            if let confidence = request.confidence { DeskConfidenceLine(confidence: confidence).deskFrame("confidence:\(request.id)") }
            // One compact secondary context block: Note (or Goal if no note), click to expand/edit.
            if hasNote, let note {
                VStack(alignment: .leading, spacing: 5) {
                    Text(note)
                        .font(.subheadline)
                        .foregroundStyle(Color.metadata)
                        .lineLimit(expanded ? nil : 2)
                        .fixedSize(horizontal: false, vertical: true)
                    if expanded, hasGoal, let goal {
                        Button {
                            desk.editingGoal = .init(id: request.id, title: request.text, goal: goal)
                        } label: {
                            Label(goal, systemImage: "target")
                                .font(.caption)
                                .foregroundStyle(Color.accentColor)
                                .multilineTextAlignment(.leading)
                        }
                        .buttonStyle(.plain)
                        .help("Click to edit goal")
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture { withAnimation(.easeOut(duration: 0.15)) { expanded.toggle() } }
                .help(expanded ? "Click to collapse" : (hasGoal ? "Click to expand note and goal" : note))
                .modifier(OptionalDeskFrame(key: hasGoal ? "goal:\(request.id)" : nil))
            } else if hasGoal, let goal {
                Button {
                    desk.editingGoal = .init(id: request.id, title: request.text, goal: goal)
                } label: {
                    Label(goal, systemImage: "target")
                        .font(.subheadline)
                        .foregroundStyle(Color.metadata)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain)
                .help("Goal: \(goal) (click to edit)")
                .deskFrame("goal:\(request.id)")
            }
            if let reason = request.suggestedDoneReason, !reason.isEmpty {
                DeskSuggestDoneBanner(reason: reason) { Task { await desk.markDone(request) } }
            }
            DeskSourceLine(id: request.id, origin: request.origin, check: request.check,
                           writeBack: { Task { await desk.writeBack(request.id, in: model) } })
            HStack(spacing: 6) {
                if busy { ProgressView().controlSize(.small) }
                // The place chip at the top changes the place; with none yet, Start asks for one first.
                Button(busy ? "Starting\u{2026}" : "Start") { if place == nil { choosing = true } else { starting = true } }
                    .buttonStyle(.accent)
                    .fixedSize()
                    .disabled(busy)
                    .help(place.map { "Start in \($0.name): choose the model, or continue a session already there" } ?? "Choose a place, then start")
                    .popover(isPresented: $starting, arrowEdge: .bottom) {
                        DeskStartPopover(step: DeskStartStep(request: request, desk: desk)) { starting = false }
                    }
                    .deskFrame("start:\(request.id)")
                Spacer(minLength: 0)
                Button { Task { await desk.markDone(request) } } label: {
                    Image(systemName: "checkmark")
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .disabled(busy)
                .help("Mark done (finished outside Chatterbox)")
                .accessibilityLabel("Mark done")
                .deskFrame("markDone:\(request.id)")
                Button { Task { await desk.ignore(request) } } label: {
                    Image(systemName: "trash")
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .disabled(busy)
                .help("Remove from Desk")
                .accessibilityLabel("Remove")
                .deskFrame("ignore:\(request.id)")
            }
            .padding(.top, 2)
        }
        .deskCard()
        .popover(isPresented: $linking, arrowEdge: .bottom) {
            if let place {
                DeskLinkPopover(request: request, place: place, desk: desk) { linking = false }
            }
        }
        .accessibilityElement(children: .contain)
        .contextMenu {
            if desk.hasTasks, place != nil {
                Button("Link a Thread…", systemImage: "link") { linking = true }
            }
            Button("Sync Updates", systemImage: "arrow.triangle.2.circlepath") { Task { await desk.syncTask(request.id, in: model) } }
            Button(request.goal == nil ? "Set Goal…" : "Edit Goal…", systemImage: "target") {
                desk.editingGoal = .init(id: request.id, title: request.text, goal: request.goal ?? "")
            }
            if desk.canHold {
                Button("Waiting for response", systemImage: "ellipsis.bubble") { Task { await desk.hold(request.id, waiting: true) } }
                Button("Move to Waiting", systemImage: "clock") { Task { await desk.hold(request.id) } }
            }
        }
        .accessibilityLabel("Request: \(request.text)")
        .deskFrame("request:\(request.id)")
    }
}

private struct OptionalDeskFrame: ViewModifier {
    let key: String?
    func body(content: Content) -> some View {
        if let key { content.deskFrame(key) } else { content }
    }
}

/// Where a request will start, or "Choose a place" when nothing clearly fits.
private struct DeskPlaceChip: View {
    let place: Companion.DeskPlace?
    @Environment(\.deskScopeColors) private var colors
    var body: some View {
        let tint = place.map { DeskScopeColor.color($0.name, in: colors) }
        HStack(spacing: 5) {
            Image(systemName: place.map(DeskText.icon(place:)) ?? "mappin.and.ellipse")
            Text(place?.name ?? "Choose a place").lineLimit(1)
            Image(systemName: "chevron.down").font(.caption2.weight(.semibold)).foregroundStyle(Color.metadata)
        }
        .font(.callout.weight(.medium))
        .foregroundStyle(tint ?? Color.attention)
        .padding(.horizontal, 10).padding(.vertical, 5)
        .background(Capsule().fill((tint ?? Color.attention).opacity(tint == nil ? 0.12 : 0.18)))
        .overlay(Capsule().strokeBorder((tint ?? Color.attention).opacity(tint == nil ? 0.6 : 0.35)))
        .contentShape(Capsule())
    }
}

/// Start's step, for one request: the model it runs on, and sessions already in its place
/// doing the same work (a clear match is chosen). The model shows the chosen session's own (or
/// a new session's, as New Chat would start one there) until one is picked here; continuing on
/// another switches that session to it. Tests drive it directly.
@MainActor
@Observable
final class DeskStartStep {
    let request: Companion.DeskRequest
    @ObservationIgnored let desk: DeskModel
    /// Sessions in the place like this work; nil while they load.
    private(set) var threads: [Companion.DeskThread]?
    /// The session to continue; nil: a new one. `choose` changes it.
    private(set) var continuing: UUID?
    /// The model shown: the choice's own, or with the picks made here; nil from an older service.
    private(set) var options: Companion.ChatOptions?
    /// The chosen session's own model (or a new session's), to tell a switch.
    private(set) var base: Companion.ChatOptions?
    /// Picked here by hand; then choosing another session keeps them.
    private(set) var picks = Companion.SettingsRequest()
    private(set) var loaded = false

    /// The task's name, editable before it starts.
    var title: String

    init(request: Companion.DeskRequest, desk: DeskModel) {
        self.request = request
        self.desk = desk
        title = request.text
    }

    var place: Companion.DeskPlace? { desk.place(for: request) }
    var continued: Companion.DeskThread? { threads?.first { $0.id == continuing } }
    /// Starting new: in a project, a work thread of its session (plans/work-threads.md).
    var newTitle: String { place?.kind == "project" ? "New work thread for \(place?.name ?? "the project")" : "New session" }
    var newDetail: String {
        place?.kind == "project" ? "A fresh thread in \(place?.name ?? "the project"); its result goes back to the project's session"
            : "In \(place?.name ?? "this place")"
    }
    /// The provider in use: an open model's, or the agent's.
    var provider: String { options.map { $0.openModel != nil ? "open" : $0.backend } ?? "claude" }

    /// Picked here, and not what the chosen session (or a new one) runs on already.
    var switching: Bool {
        guard !picks.isEmpty, let options, let base else { return false }
        return !options.sameModel(as: base)
    }
    /// Continuing on another agent waits until the session's reply is done.
    var blocked: Bool {
        guard let continued, continued.isRunning, switching else { return false }
        return options?.backend != base?.backend
    }
    /// What Continue does: the session's next message, on its model or switched to the one picked.
    var continueNote: String? {
        guard let continued else { return nil }
        let said = "It goes to that session as its next message"
        guard switching else { return "\(said), on its own model (\(Self.chip(base) ?? continued.settings ?? "as it is"))." }
        if blocked { return "\(said). It's working now, so its agent can change only once it's done." }
        return "\(said), switching it to \(Self.chip(options) ?? "the model picked")."
    }

    /// The model as its chip reads: "Opus 5.5 · Medium" (with none chosen, the model's default).
    static func chip(_ options: Companion.ChatOptions?) -> String? {
        guard let options else { return nil }
        if let open = options.openModel { return "\(open) \u{00B7} PC" }
        guard let model = options.currentModel else { return nil }
        guard !model.efforts.isEmpty else { return model.name }
        let level = options.effort.isEmpty ? model.defaultEffort.map(EffortNames.label) ?? "Default effort" : EffortNames.label(options.effort)
        return "\(model.name) \u{00B7} \(level)"
    }

    /// The place's sessions like this work, and the model; picks start over.
    func load() async {
        guard let place else { return }
        picks = .init()
        let found = await desk.threads(for: request, in: place)
        threads = found
        continuing = found.first { $0.match == "clear" }?.id
        await follow()
        loaded = true
    }

    /// Continue in a session already there, or (nil) start a new one; the model follows the
    /// choice unless one was picked here.
    func choose(_ chat: UUID?) async {
        guard chat != continuing else { return }
        continuing = chat
        await follow()
    }

    private func follow() async {
        guard let place else { return }
        let target = continuing
        let own = await desk.options(in: place, picks: .init(), chat: target)
        // Chosen again meanwhile: that one's answer counts.
        guard target == continuing else { return }
        base = own
        if picks.isEmpty { options = own }
    }

    /// One change to the agent, model or effort, as New Chat takes it.
    func pick(_ change: Companion.SettingsRequest) async {
        guard let place else { return }
        picks.add(change, backend: options?.backend)
        if let fresh = await desk.options(in: place, picks: picks, chat: continuing) { options = fresh }
    }

    /// A model of `provider`'s ("claude", "codex" or "open"), as picking it would change things.
    func change(picking id: String, of provider: String) -> Companion.SettingsRequest {
        switch provider {
        case "open": .init(openModel: id)
        case options?.backend: .init(model: id)
        default: .init(backend: provider, model: id)
        }
    }

    func models(of provider: String) -> [Companion.ModelOption] {
        switch provider {
        case "open": options?.openModels ?? []
        default: options?.models(for: provider) ?? []
        }
    }

    func start() async {
        // Only what was picked: otherwise it starts as a new session there would, or the
        // session continues on its own model. Continuing, the session switches to it.
        var settings: Companion.SettingsRequest?
        if !picks.isEmpty, let options {
            let open = options.openModel
            settings = .init(backend: options.backend, model: open == nil ? options.model : nil, effort: open == nil ? options.effort : nil, openModel: open)
        }
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        await desk.start(request, continuing: continued, settings: settings, title: name.isEmpty || name == request.text ? nil : name)
    }
}

/// Start: the place (Change picks another), the agent, model and effort, then "Continue in"
/// sessions already there doing the same work, or a new session. Start sends the choice.
struct DeskStartPopover: View {
    @State var step: DeskStartStep
    let done: () -> Void
    @State private var changingPlace = false
    /// Which provider's models the model menu lists; nil: the one in use.
    @State private var browsing: String?

    private var placeKey: String { step.place.map { "\($0.kind)|\($0.id?.uuidString ?? $0.name)" } ?? "" }

    var body: some View {
        Group {
            if changingPlace {
                DeskPlacePicker(request: step.request, desk: step.desk) { changingPlace = false }
            } else {
                content.frame(width: 400)
            }
        }
        .task(id: placeKey) { browsing = nil; await step.load() }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Start").font(.headline)
                // Its name: the task and its new thread take it (Shelby, November 24).
                TextField("Name", text: Binding(get: { step.title }, set: { step.title = $0 }), axis: .vertical)
                    .textFieldStyle(.roundedBorder).lineLimit(1...3)
                    .deskFrame("startName")
            }
            if let place = step.place {
                HStack(spacing: 8) {
                    Image(systemName: DeskText.icon(place: place)).foregroundStyle(.secondary).frame(width: 18)
                    Text(place.name).font(.body.weight(.medium)).lineLimit(1)
                    Spacer(minLength: 8)
                    Button("Change") { changingPlace = true }.controlSize(.small)
                        .deskFrame("startChange")
                }
            }
            modelChoice
            threadChoices
            if step.threads?.isEmpty != false, step.place?.kind == "project" {
                Label(step.newDetail, systemImage: "arrow.triangle.branch").font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let note = step.continueNote {
                Text(note).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    .deskFrame("startContinueNote")
            }
            HStack {
                if !step.loaded { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel", action: done).keyboardShortcut(.cancelAction)
                Button(step.continuing == nil ? "Start" : "Continue") {
                    let step = step
                    done()
                    Task { await step.start() }
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.accent)
                .disabled(!step.loaded || step.blocked)
                .deskFrame("startConfirm")
            }
        }
        .padding(14)
    }

    /// Continue in each session like this work, or a new session; nothing when there are none.
    @ViewBuilder private var threadChoices: some View {
        if let threads = step.threads, !threads.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text("Already in \(step.place?.name ?? "this place")").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                ForEach(threads) { thread in
                    DeskStartChoice(title: "Continue in \(thread.title)",
                                    detail: [thread.task.map { "Its task \u{201C}\($0)\u{201D} goes back to To do" },
                                             thread.isRunning ? "Working now; it goes next" : nil, thread.settings].compactMap { $0 }.joined(separator: " \u{00B7} "),
                                    selected: step.continuing == thread.id) { Task { await step.choose(thread.id) } }
                        .deskFrame("thread:\(thread.id)")
                }
                DeskStartChoice(title: step.newTitle, detail: step.newDetail, selected: step.continuing == nil) { Task { await step.choose(nil) } }
                    .deskFrame("thread:new")
            }
        }
    }

    /// The provider, then its models in a menu, as the phone has them.
    @ViewBuilder private var modelChoice: some View {
        if let options = step.options {
            let shown = browsing ?? step.provider
            let models = step.models(of: shown)
            let current = shown == step.provider ? models.first { $0.id == (options.openModel ?? options.model) } : nil
            VStack(alignment: .leading, spacing: 6) {
                Picker("Provider", selection: Binding(get: { shown }, set: { browsing = $0 == step.provider ? nil : $0 })) {
                    Text("Claude").tag("claude")
                    Text("Codex").tag("codex")
                    if options.geminiModels != nil { Text("Gemini").tag("gemini") }
                    if options.openModels != nil { Text("Open models").tag("open") }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .deskFrame("startProvider")
                Picker("Model", selection: Binding(get: { current?.id }, set: { id in
                    guard let id else { return }
                    let change = step.change(picking: id, of: shown)
                    browsing = nil
                    Task { await step.pick(change) }
                })) {
                    if current == nil { Text("Choose a model").tag(String?.none) }
                    ForEach(models) { Text($0.name).tag(Optional($0.id)) }
                }
                .pickerStyle(.menu)
                .disabled(models.isEmpty)
                .deskFrame("startModel")
                if let detail = current?.detail, !detail.isEmpty {
                    Text(detail).font(.caption).foregroundStyle(.secondary)
                } else if current == nil, shown != step.provider {
                    Text("Picking one switches to \(shown == "open" ? "an open model" : Backend.label(shown)).").font(.caption).foregroundStyle(.secondary)
                }
                if shown == step.provider, options.openModel == nil, let model = current, !model.efforts.isEmpty {
                    Picker("Effort", selection: Binding(get: { options.effort.isEmpty ? model.defaultEffort ?? "" : options.effort }, set: { effort in
                        Task { await step.pick(.init(effort: effort)) }
                    })) {
                        ForEach(model.efforts, id: \.self) { Text(EffortNames.label($0)).tag($0) }
                    }
                    .pickerStyle(.menu)
                    .deskFrame("startEffort")
                }
            }
        }
    }
}

/// One choice in the start step: a radio-style row.
private struct DeskStartChoice: View {
    let title: String
    let detail: String
    let selected: Bool
    let choose: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: choose) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(selected ? Color.accentColor : Color.secondary).padding(.top, 1)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).lineLimit(1)
                    if !detail.isEmpty { Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 6).padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 6).fill(hovered ? Color.primary.opacity(0.07) : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// The place chip's list: every Studio and project, with what belongs in each.
struct DeskAskPlacePicker: View {
    let current: Companion.DeskPlace?
    let desk: DeskModel
    let fallbackPlaces: [Companion.DeskPlace]
    let pick: (Companion.DeskPlace?) -> Void
    @State private var filter = ""

    private var options: [Companion.DeskPlace] {
        let base = desk.places.isEmpty ? fallbackPlaces : desk.places
        return base.filter { $0.kind != "loose" && DeskText.matches($0, filter) }
    }

    var body: some View {
        let places = options
        VStack(alignment: .leading, spacing: 0) {
            Text("Tag to Studio or project").font(.headline).padding(.horizontal, 14).padding(.top, 12)
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Filter Studios & projects", text: $filter).textFieldStyle(.plain)
            }
            .padding(7).background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 7))
            .padding(10)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if filter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Button { pick(nil) } label: {
                            HStack(alignment: .center, spacing: 10) {
                                Image(systemName: "sparkles").frame(width: 18).foregroundStyle(.secondary)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Auto-detect").font(.body.weight(.medium))
                                    Text("Let the Desk suggest a Studio or project").font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 6)
                                if current == nil { Image(systemName: "checkmark").foregroundStyle(.tint) }
                            }
                            .padding(.horizontal, 8).padding(.vertical, 6)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        Divider().padding(.vertical, 4)
                    }
                    if desk.loadingPlaces && places.isEmpty {
                        ProgressView().frame(maxWidth: .infinity).padding(24)
                    } else if places.isEmpty {
                        Text("No matching Studios or projects").foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(24)
                    } else {
                        ForEach(places, id: \.self) { place in
                            DeskPlaceOption(place: place, selected: place.name.caseInsensitiveCompare(current?.name ?? "") == .orderedSame && (current?.id == nil || place.id == current?.id)) {
                                pick(place)
                            }
                        }
                    }
                }
                .padding(6)
            }
            .frame(maxHeight: 380)
        }
        .frame(width: 360)
        .task { await desk.loadPlaces() }
    }
}

struct DeskPlacePicker: View {
    let request: Companion.DeskRequest
    let desk: DeskModel
    let done: () -> Void
    @State private var filter = ""

    var body: some View {
        let current = desk.place(for: request)
        let places = desk.placeOptions.filter { DeskText.matches($0, filter) }
        VStack(alignment: .leading, spacing: 0) {
            Text("Where should this go?").font(.headline).padding(.horizontal, 14).padding(.top, 12)
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Filter places", text: $filter).textFieldStyle(.plain)
            }
            .padding(7).background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 7))
            .padding(10)
            Divider()
            if desk.loadingPlaces && desk.places.isEmpty {
                ProgressView().frame(maxWidth: .infinity).padding(24)
            } else if places.isEmpty {
                Text("No matching places").foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(24)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(places, id: \.self) { place in
                            DeskPlaceOption(place: place, selected: place == current) {
                                desk.choose(place, for: request)
                                Task { await desk.persistPlace(place, for: request.id) }
                                done()
                            }
                        }
                    }
                    .padding(6)
                }
                .frame(maxHeight: 380)
            }
        }
        .frame(width: 380)
        .task { await desk.loadPlaces() }
    }
}

private struct DeskPlaceOption: View {
    let place: Companion.DeskPlace
    let selected: Bool
    let choose: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: choose) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: DeskText.icon(place: place)).frame(width: 18).foregroundStyle(.secondary).padding(.top, 2)
                VStack(alignment: .leading, spacing: 2) {
                    Text(place.name).font(.body.weight(.medium)).lineLimit(1)
                    if let detail = DeskText.detailLine(place.detail) {
                        Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
                Spacer(minLength: 6)
                if selected { Image(systemName: "checkmark").foregroundStyle(.tint) }
            }
            .padding(.horizontal, 8).padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 6).fill(hovered ? Color.primary.opacity(0.08) : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

// MARK: - Tasks (plans/work-threads.md)

/// What a card's thread is doing, as its task says it, when that says more than its name.
private struct DeskTaskText: View {
    let text: String?
    let title: String
    let subtitle: String?
    var quiet = false

    var body: some View {
        if let text, ![title, subtitle].contains(where: { $0?.caseInsensitiveCompare(text) == .orderedSame }) {
            Label { Text(text).lineLimit(2) } icon: { Image(systemName: "checklist") }
                .font(quiet ? .caption : .subheadline).foregroundStyle(Color.metadata)
        }
    }
}

/// Under a Needs you card: its task, or that it isn't one, with Make this a task.
private struct DeskTaskLine: View {
    let chatID: UUID
    let task: UUID?
    let text: String?
    let desk: DeskModel

    var body: some View {
        if desk.hasTasks {
            HStack(spacing: 6) {
                if let text, task != nil {
                    Label { Text(text).lineLimit(1) } icon: { Image(systemName: "checklist") }
                        .font(.caption).foregroundStyle(Color.metadata)
                } else {
                    Text("Not a task").font(.caption).foregroundStyle(Color.metadata)
                    Button("Make this a task") { Task { await desk.makeTask(chatID) } }
                        .buttonStyle(.link).font(.caption)
                        .disabled(desk.tasking.contains(chatID))
                        .help("Put this thread on the board as a task, so it moves across it until you mark it complete")
                        .deskFrame("makeTask:\(chatID)")
                }
                Spacer(minLength: 0)
            }
        }
    }
}

/// A card's menu: Edit Goal, Hold, Unlink its task, or Make this a task.
private struct DeskTaskMenuItems: View {
    let chatID: UUID
    let task: UUID?
    var taskTitle: String = "Task"
    var goal: String? = nil
    let desk: DeskModel
    var canHoldHere = true

    var body: some View {
        if desk.hasTasks {
            if let task {
                Button(goal == nil ? "Set Goal…" : "Edit Goal…", systemImage: "target") {
                    desk.editingGoal = .init(id: task, title: taskTitle, goal: goal ?? "")
                }
                if desk.canHold && canHoldHere {
                    Button("Waiting for response", systemImage: "ellipsis.bubble") { Task { await desk.hold(task, waiting: true) } }
                    Button("Put on hold", systemImage: "pause.circle") { Task { await desk.hold(task) } }
                }
                Button("Unlink Task", systemImage: "link.badge.plus") { Task { await desk.unlink(task) } }
            } else {
                Button("Make This a Task", systemImage: "checklist") { Task { await desk.makeTask(chatID) } }
            }
        }
    }
}

/// A To do card's Link: every thread already in its place, best matches first; picking one
/// links the task to it. One carrying another task asks first (that task goes back to To do).
struct DeskLinkPopover: View {
    let request: Companion.DeskRequest
    let place: Companion.DeskPlace
    let desk: DeskModel
    let done: () -> Void
    @State private var threads: [Companion.DeskThread]?
    /// A thread carrying another task, waiting for Link Anyway.
    @State private var confirming: Companion.DeskThread?
    @State private var search = ""
    @FocusState private var searching: Bool

    /// Threads whose name or task has every word typed.
    private func matching(_ threads: [Companion.DeskThread]) -> [Companion.DeskThread] {
        let words = search.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return threads }
        return threads.filter { thread in
            let text = thread.title + " " + (thread.task ?? "")
            return words.allSatisfy { text.localizedStandardContains($0) }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Link a thread").font(.headline)
                Text("In \(place.name). This task moves with the thread you pick.").font(.caption).foregroundStyle(.secondary)
            }
            if let threads {
                if threads.isEmpty {
                    Text("No threads in \(place.name) yet.").foregroundStyle(.secondary).padding(.vertical, 8)
                } else {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                        TextField("Search threads", text: $search).textFieldStyle(.plain).focused($searching)
                            .accessibilityLabel("Search threads")
                        if !search.isEmpty {
                            Button { search = "" } label: { Image(systemName: "xmark.circle.fill") }
                                .buttonStyle(.borderless).foregroundStyle(.secondary).accessibilityLabel("Clear search")
                        }
                    }
                    .padding(7).background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 7))
                    .deskFrame("linkSearch")
                    let shown = matching(threads)
                    if shown.isEmpty {
                        Text("No threads match \u{201C}\(search)\u{201D}.").font(.callout).foregroundStyle(.secondary).padding(.vertical, 8)
                    }
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(shown) { thread in
                                DeskStartChoice(title: thread.title,
                                                detail: [thread.match == "clear" ? "Best match" : thread.match == "possible" ? "Similar work" : nil,
                                                         thread.task.map { "Has a task: \($0)" }, thread.isRunning ? "Working now" : nil]
                                                    .compactMap { $0 }.joined(separator: " \u{00B7} "),
                                                selected: confirming?.id == thread.id) { pick(thread) }
                                    .deskFrame("linkThread:\(thread.id)")
                            }
                        }
                    }
                    // Room for at least five threads at a time (each row is about 48 points);
                    // a popover otherwise squeezes the list to a row or two.
                    .frame(height: CGFloat(min(max(matching(threads).count, 1), 7)) * 50)
                    .deskFrame("linkList")
                }
            } else {
                ProgressView().frame(maxWidth: .infinity).padding(16)
            }
            if let confirming {
                VStack(alignment: .leading, spacing: 6) {
                    Text("\u{201C}\(confirming.title)\u{201D} already carries a task\(confirming.task.map { ": \u{201C}\($0)\u{201D}" } ?? ""). Linking this one sends that back to To do.")
                        .font(.caption).fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Spacer()
                        Button("Cancel") { self.confirming = nil }
                        Button("Link Anyway") { link(confirming, replace: true) }.buttonStyle(.accent)
                            .deskFrame("linkAnyway")
                    }
                }
                .padding(8).background(Color.attention.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            }
        }
        .padding(14)
        .frame(width: 400)
        .task { threads = await desk.allThreads(for: request, in: place); searching = true }
    }

    private func pick(_ thread: Companion.DeskThread) {
        if thread.task != nil { confirming = thread } else { link(thread, replace: false) }
    }

    private func link(_ thread: Companion.DeskThread, replace: Bool) {
        Task {
            if await desk.link(request.id, to: thread.id, replace: replace) { done() } else { confirming = thread }
        }
    }
}

// MARK: - Working, Review, Done

/// A session working now: unified single-box card; a click opens it.
private struct DeskWorkingCard: View {
    @Environment(AppModel.self) private var model
    let item: Companion.DeskWorking
    let desk: DeskModel
    @State private var hovered = false

    var body: some View {
        let session = model.sessions.first { $0.id == item.id }
        let displayTitle = Companion.deskTitle(item.title, task: item.taskText)
        let age = ShortAge.string(since: item.since ?? session?.record.updatedAt ?? Date())
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                if let place = item.place { DeskScopeTag(name: place) }
                HStack(spacing: 4) {
                    ActivitySpinner(color: .blue).frame(width: 9, height: 9)
                    Text("Working")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.blue)
                }
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(Capsule().fill(Color.blue.opacity(0.14)))
                Spacer(minLength: 4)
                if let session {
                    SessionProviderIcon(session: session, size: 13)
                }
                Text(age.isEmpty ? "now" : age)
                    .font(.caption)
                    .foregroundStyle(Color.metadata)
                    .lineLimit(1)
            }
            Text(displayTitle)
                .font(.body.weight(.medium))
                .lineLimit(3)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let activity = item.activity, !activity.isEmpty {
                Text(activity)
                    .font(.subheadline)
                    .foregroundStyle(Color.metadata)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let goal = item.goal, !goal.isEmpty {
                DeskGoalLine(goal: goal, edit: item.task.map { id in { desk.editingGoal = .init(id: id, title: displayTitle, goal: goal) } })
                    .deskFrame("goal:\(item.id)")
            }
            DeskSourceLine(id: item.task ?? item.id, origin: item.origin, check: item.check,
                           writeBack: item.task.map { task in { Task { await desk.writeBack(task, in: model) } } })
        }
        .deskCard(fill: Color(nsColor: .controlBackgroundColor).opacity(hovered ? 0.85 : 1))
        .contentShape(Rectangle())
        .onTapGesture { desk.openWorking(item.id, in: model) }
        .onHover { hovered = $0 }
        .contextMenu {
            Button("Open Session") { desk.openWorking(item.id, in: model) }
            DeskTaskMenuItems(chatID: item.id, task: item.task, taskTitle: displayTitle, goal: item.goal, desk: desk, canHoldHere: false)
        }
        .help("\(displayTitle) is working. Click to open it.")
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(displayTitle), working\(item.activity.map { ": " + $0 } ?? "")")
        .deskFrame("workingOpen:\(item.id)")
        .deskFrame("working:\(item.id)")
    }
}

/// An active ongoing task: unified single-box card matching To do / Waiting / Done.
/// Click the card body to open the session; ✓ marks complete; ··· holds Waiting / Sync / Silence.
private struct DeskReadyRow: View {
    @Environment(AppModel.self) private var model
    let item: Companion.DeskReady
    let desk: DeskModel
    @State private var hovered = false

    var body: some View {
        let session = model.sessions.first { $0.id == item.id }
        let displayTitle = Companion.deskTitle(item.title, task: item.taskText)
        let age = ShortAge.string(since: session?.record.updatedAt ?? item.finishedAt)
        let summary = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
        VStack(alignment: .leading, spacing: 8) {
            Button { desk.open(item.id, in: model) } label: {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        if let place = item.place { DeskScopeTag(name: place) }
                        Spacer(minLength: 4)
                        if let session {
                            SessionProviderIcon(session: session, size: 13)
                        }
                        Text(age.isEmpty ? "now" : age)
                            .font(.caption)
                            .foregroundStyle(Color.metadata)
                            .lineLimit(1)
                    }
                    Text(displayTitle)
                        .font(.body.weight(.medium))
                        .lineLimit(3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if !summary.isEmpty && summary.caseInsensitiveCompare(displayTitle) != .orderedSame {
                        Text(summary)
                            .font(.subheadline)
                            .foregroundStyle(Color.metadata)
                            .lineLimit(2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .deskFrame("readyOpen:\(item.id)")

            if let reason = item.suggestedDoneReason, !reason.isEmpty {
                DeskSuggestDoneBanner(reason: reason) { Task { await desk.complete(item) } }
            }
            DeskSourceLine(id: item.task ?? item.id, origin: item.origin, check: item.check,
                           writeBack: item.task.map { task in { Task { await desk.writeBack(task, in: model) } } })

            HStack(spacing: 6) {
                Menu {
                    Button("Open Session", systemImage: "arrow.up.forward.square") { desk.open(item.id, in: model) }
                    if desk.canHold, let task = item.task {
                        Button("Waiting for response", systemImage: "ellipsis.bubble") { Task { await desk.hold(task, waiting: true) } }
                        Button("Move to Waiting", systemImage: "clock") { Task { await desk.hold(task) } }
                    }
                    Button("Sync Updates", systemImage: "arrow.triangle.2.circlepath") { Task { await desk.syncTask(item.task ?? item.id, in: model) } }
                    if let task = item.task {
                        Button(item.goal == nil ? "Set Goal…" : "Edit Goal…", systemImage: "target") {
                            desk.editingGoal = .init(id: task, title: displayTitle, goal: item.goal ?? "")
                        }
                        Button("Unlink Task", systemImage: "link.badge.plus") { Task { await desk.unlink(task) } }
                    }
                    if desk.canSilence {
                        Divider()
                        Button("Silence", systemImage: "bell.slash") { Task { await desk.silence(item) } }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.metadata)
                        .frame(width: 24, height: 22)
                        .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("More actions (Waiting, Sync, Goal, Silence)")
                .deskFrame("readyMenu:\(item.id)")

                Spacer(minLength: 0)

                Button { Task { await desk.complete(item) } } label: {
                    Image(systemName: "checkmark").font(.caption.weight(.bold)).foregroundStyle(.white)
                        .frame(width: 30, height: 22)
                        .background(Capsule().fill(desk.canSilence ? Color.green : Color.green.opacity(0.4)))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Complete")
                .disabled(!desk.canSilence)
                .help("Mark done (archives the session; Reopen brings it back from Done)")
                .deskFrame("complete:\(item.id)")
            }
            .padding(.top, 2)
        }
        .deskCard(fill: Color(nsColor: .controlBackgroundColor).opacity(hovered ? 0.85 : 1))
        .onHover { hovered = $0 }
        .contextMenu {
            Button("Open Session") { desk.open(item.id, in: model) }
            Button("Sync Updates", systemImage: "arrow.triangle.2.circlepath") { Task { await desk.syncTask(item.task ?? item.id, in: model) } }
            if desk.canSilence {
                Button("Mark Complete", systemImage: "checkmark.circle") { Task { await desk.complete(item) } }
                DeskTaskMenuItems(chatID: item.id, task: item.task, taskTitle: displayTitle, goal: item.goal, desk: desk)
                Divider()
                Button("Silence", systemImage: "bell.slash") { Task { await desk.silence(item) } }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(displayTitle), active")
        .accessibilityAction(named: "Mark Complete") { Task { await desk.complete(item) } }
        .deskFrame("ready:\(item.id)")
    }
}

/// A task completed this week: unified compact card; Reopen brings it back.
private struct DeskDoneRow: View {
    @Environment(AppModel.self) private var model
    let item: Companion.DeskDone
    let desk: DeskModel

    var body: some View {
        let age = ShortAge.string(since: item.completedAt)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                if let place = item.place { DeskScopeTag(name: place) }
                Text(age.isEmpty ? "now" : age)
                    .font(.caption)
                    .foregroundStyle(Color.metadata)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button("Reopen") { Task { await desk.reopen(item) } }
                    .controlSize(.small)
                    .disabled(!desk.canSilence || desk.reopening.contains(item.id) || desk.dismissingDone.contains(item.id))
                    .help("Unarchive the session and reopen its task")
                    .deskFrame("reopen:\(item.id)")
                Button { Task { await desk.dismissDone(item) } } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .foregroundStyle(Color.metadata)
                .disabled(!desk.canSilence || desk.reopening.contains(item.id) || desk.dismissingDone.contains(item.id))
                .help("Dismiss from Done — keeps the archived session")
                .accessibilityLabel("Dismiss")
                .deskFrame("dismissDone:\(item.id)")
            }
            Text(item.title)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(Color.metadata)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
            DeskSourceLine(id: item.task ?? item.id, origin: item.origin, check: item.check,
                           writeBack: item.task.map { task in { Task { await desk.writeBack(task, in: model) } } })
        }
        .deskCard(fill: Color.primary.opacity(0.03), stroke: Color.primary.opacity(0.07))
        .contextMenu {
            Button("Reopen", systemImage: "arrow.uturn.backward") { Task { await desk.reopen(item) } }
                .disabled(!desk.canSilence)
            Button("Dismiss from Done", systemImage: "xmark") { Task { await desk.dismissDone(item) } }
                .disabled(!desk.canSilence)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(item.title), completed")
        .accessibilityAction(named: "Dismiss") { Task { await desk.dismissDone(item) } }
        .deskFrame("done:\(item.id)")
    }
}


/// What a finished thread made or points to, under its Review card: files and images open in
/// their app (Quick Look-able), links in the browser.
private struct DeskAssetLinks: View {
    let assets: [Companion.DeskAsset]

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(assets, id: \.self) { asset in
                Button { open(asset) } label: {
                    Label(asset.title, systemImage: asset.kind == "image" ? "photo" : asset.kind == "link" ? "link" : "doc")
                        .font(.subheadline).lineLimit(1).truncationMode(.middle)
                }
                .buttonStyle(.link)
                .help(asset.path ?? asset.url ?? "")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("What it made")
    }

    private func open(_ asset: Companion.DeskAsset) {
        if let path = asset.path { NSWorkspace.shared.open(URL(fileURLWithPath: path)) }
        else if let link = asset.url.flatMap(URL.init(string:)) { NSWorkspace.shared.open(link) }
    }
}

/// Where a task came from (plans/source-linked-tasks.md): a ClickUp or email badge (a click opens
/// it), and in amber what disagrees with the board, with the offers: the change in the source
/// (an agent makes it; nothing changes there without this tap) and moving the task to match.
private struct DeskSourceLine: View {
    let id: UUID
    let origin: Companion.DeskOrigin?
    let check: Companion.DeskOriginCheck?
    var matchLabel: String? = nil
    var match: (() -> Void)? = nil
    var writeBack: (() -> Void)? = nil

    var body: some View {
        if let origin {
            VStack(alignment: .leading, spacing: 6) {
                // Only show the source status pill once an actual status is known (never "Not checked yet").
                HStack(spacing: 8) {
                    if let status = origin.status, !status.isEmpty {
                        Text(origin.statusText)
                            .font(.caption2.weight(.semibold)).lineLimit(1)
                            .padding(.horizontal, 7).padding(.vertical, 2)
                            .foregroundStyle(DeskSourceText.color(origin.statusTone))
                            .background(DeskSourceText.color(origin.statusTone).opacity(0.16), in: Capsule())
                            .help(origin.checkedAt.map { "\(origin.sourceName) status, checked \(DeskText.ago($0))" } ?? "Check for updates on the Desk reads its status from \(origin.sourceName)")
                            .accessibilityLabel("\(origin.sourceName) status: \(origin.statusText)")
                            .deskFrame("sourceStatus:\(id)")
                    }
                    Button { origin.url.flatMap(URL.init(string:)).map { _ = NSWorkspace.shared.open($0) } } label: {
                        HStack(spacing: 4) {
                            Image(systemName: origin.kind == "email" ? "envelope" : "checklist")
                            Text(origin.linkText).lineLimit(1).truncationMode(.middle)
                            if origin.url != nil { Image(systemName: "arrow.up.right").font(.caption2.weight(.semibold)) }
                        }
                        .font(.caption.weight(.medium))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(origin.url == nil ? Color.metadata : Color.accentColor)
                    .disabled(origin.url == nil)
                    .help(DeskSourceText.help(origin))
                    .accessibilityLabel("\(origin.sourceName): \(origin.linkText)")
                    .deskFrame("source:\(id)")
                }
                if let check {
                    Label(check.warning, systemImage: "exclamationmark.triangle.fill")
                        .font(.subheadline.weight(.medium)).foregroundStyle(Color.attention)
                        .fixedSize(horizontal: false, vertical: true)
                        .deskFrame("sourceWarning:\(id)")
                    HStack(spacing: 8) {
                        if let offer = check.writeBack, let writeBack {
                            Button(offer, action: writeBack)
                                .controlSize(.small)
                                .help("Asks an agent to do this with its connector. Nothing changes in \(origin.kind == "email" ? "your email" : "ClickUp") until it does; an email is only drafted.")
                                .deskFrame("writeBack:\(id)")
                        }
                        if check.match == "done", let match, let matchLabel {
                            Button(matchLabel, action: match)
                                .controlSize(.small)
                                .help("Move it to Done here, to match its source")
                                .deskFrame("match:\(id)")
                        }
                    }
                }
            }
            .padding(.top, 2)
        }
    }
}

enum DeskSourceText {
    static func color(_ tone: Companion.DeskOriginTone) -> Color {
        switch tone {
        case .done: .green
        case .review: .purple
        case .active: .blue
        case .blocked: .orange
        case .waiting, .unknown: Color.metadata
        }
    }

    /// "ClickUp · In progress · Camp schedule", "Email · New reply from Lauren".
    static func badge(_ origin: Companion.DeskOrigin) -> String {
        var parts = [origin.kind == "email" ? "Email" : "ClickUp"]
        if let status = origin.status, !status.isEmpty {
            let shown = status.prefix(1).uppercased() + status.dropFirst()
            parts.append(origin.kind == "email" && status.lowercased() == "new reply" ? shown + (origin.replyFrom.map { " from " + $0 } ?? "") : shown)
        }
        if let title = origin.title, !title.isEmpty { parts.append(title) }
        return parts.joined(separator: " \u{00B7} ")
    }

    static func help(_ origin: Companion.DeskOrigin) -> String {
        let checked = origin.checkedAt.map { " Checked \($0.formatted(.relative(presentation: .named)))." } ?? " Not checked yet."
        return (origin.url.map { "Open \($0)." } ?? "\(origin.kind == "email" ? "Message" : "Task") id \(origin.id).") + checked
    }
}

/// The rubric's answer on a To do card (plans/desk-confidence.md): Yes, an agent can finish it
/// without you (it starts by itself), or what needs you.
private struct DeskConfidenceLine: View {
    let confidence: Companion.DeskConfidence

    var body: some View {
        Label {
            Text(confidence.canRunAlone ? "Can run without you" : "Needs you").fontWeight(.semibold)
                + Text(" \u{00B7} " + confidence.reason)
        } icon: {
            Image(systemName: confidence.canRunAlone ? "checkmark.seal.fill" : "person.fill.questionmark")
                .foregroundStyle(confidence.canRunAlone ? Color.green : Color.attention)
        }
        .font(.subheadline)
        .foregroundStyle(Color.metadata)
        .fixedSize(horizontal: false, vertical: true)
        .help(confidence.canRunAlone
              ? "Scored Yes\(confidence.by.map { " by \($0)" } ?? ""): it starts by itself when it has a place (Settings \u{2192} Background service)."
              : "Scored No\(confidence.by.map { " by \($0)" } ?? ""): it waits for you.")
    }
}

/// On a card whose task started by itself because it scored Yes.
private struct DeskAutoStartedTag: View {
    var body: some View {
        Label("Started automatically", systemImage: "bolt.fill")
            .font(.caption.weight(.medium)).foregroundStyle(Color.metadata)
            .help("Its task was scored able to run without you, so it started by itself. Open it to check on it or stop it.")
    }
}

/// A Desk card's title as its accordion header: a click opens or closes the rest of the card.
/// `mark`: a small purple symbol after the chevron (a held card waiting for a response).
struct DeskCardTitle: View {
    let title: String
    let expanded: Bool
    var mark: String? = nil
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(Color.metadata)
                    .rotationEffect(.degrees(expanded ? 90 : 0))
                if let mark { Image(systemName: mark).font(.caption).foregroundStyle(.purple) }
                // The whole title, on as many lines as it takes: never cut with an ellipsis.
                Text(title).font(.headline).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(expanded ? "Hide the details" : "Show the details")
        .accessibilityLabel(title)
        .accessibilityValue(expanded ? "Expanded" : "Collapsed")
    }
}

/// A waiting task: unified single-box card; clicking opens & resumes it, Resume moves it back to Active.
private struct DeskHeldRow: View {
    @Environment(AppModel.self) private var model
    let item: Companion.DeskHeld
    let desk: DeskModel
    @State private var hovered = false

    var body: some View {
        let session = item.chatID.flatMap { chat in model.sessions.first { $0.id == chat } }
        let age = ShortAge.string(since: session?.record.updatedAt ?? item.heldAt)
        let note = item.note?.trimmingCharacters(in: .whitespacesAndNewlines)
        VStack(alignment: .leading, spacing: 8) {
            Button {
                Task {
                    await desk.hold(item.id, resume: true)
                    if let chat = item.chatID { desk.open(chat, in: model) }
                }
            } label: {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        if let place = item.place { DeskScopeTag(name: place) }
                        if item.isWaitingForResponse {
                            Label("Reply", systemImage: "ellipsis.bubble")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.purple)
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(Capsule().fill(Color.purple.opacity(0.14)))
                                .deskFrame("heldLabel:\(item.id)")
                        }
                        Spacer(minLength: 4)
                        if let session {
                            SessionProviderIcon(session: session, size: 13)
                        }
                        Text(age.isEmpty ? "now" : age)
                            .font(.caption)
                            .foregroundStyle(Color.metadata)
                            .lineLimit(1)
                    }
                    Text(item.text)
                        .font(.body.weight(.medium))
                        .lineLimit(3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if let note, !note.isEmpty, note.caseInsensitiveCompare(item.text) != .orderedSame {
                        Text(note)
                            .font(.subheadline)
                            .foregroundStyle(Color.metadata)
                            .lineLimit(2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(item.chatID == nil ? "Move back to Active" : "Resume and open session")

            if let reason = item.suggestedDoneReason, !reason.isEmpty {
                DeskSuggestDoneBanner(reason: reason) {
                    Task {
                        if let chat = item.chatID {
                            await desk.completeChat(chat)
                        } else {
                            await desk.markDone(item.id)
                        }
                    }
                }
            }

            HStack(spacing: 6) {
                Button("Resume") {
                    Task { await desk.hold(item.id, resume: true) }
                }
                .controlSize(.small)
                .help("Move back to Active without opening")
                .deskFrame("resume:\(item.id)")

                Menu {
                    if let chat = item.chatID {
                        Button("Open Session", systemImage: "arrow.up.forward.square") {
                            Task {
                                await desk.hold(item.id, resume: true)
                                desk.open(chat, in: model)
                            }
                        }
                    }
                    Button("Sync Updates", systemImage: "arrow.triangle.2.circlepath") { Task { await desk.syncTask(item.id, in: model) } }
                    Button(item.goal == nil ? "Set Goal…" : "Edit Goal…", systemImage: "target") {
                        desk.editingGoal = .init(id: item.id, title: item.text, goal: item.goal ?? "")
                    }
                    if item.isWaitingForResponse {
                        Button("Mark as Paused", systemImage: "pause.circle") { Task { await desk.hold(item.id) } }
                    } else {
                        Button("Waiting for Response", systemImage: "ellipsis.bubble") { Task { await desk.hold(item.id, waiting: true) } }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.metadata)
                        .frame(width: 24, height: 22)
                        .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("More actions")

                Spacer(minLength: 0)

                Button {
                    Task {
                        if let chat = item.chatID {
                            await desk.completeChat(chat)
                        } else {
                            await desk.markDone(item.id)
                        }
                    }
                } label: {
                    Image(systemName: "checkmark").font(.caption.weight(.bold)).foregroundStyle(.white)
                        .frame(width: 30, height: 22)
                        .background(Capsule().fill(Color.green))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Mark Done")
                .help("Mark done")
            }
            .padding(.top, 2)
        }
        .deskCard(fill: Color(nsColor: .controlBackgroundColor).opacity(hovered ? 0.85 : 1))
        .onHover { hovered = $0 }
        .contextMenu {
            Button(item.goal == nil ? "Set Goal…" : "Edit Goal…", systemImage: "target") {
                desk.editingGoal = .init(id: item.id, title: item.text, goal: item.goal ?? "")
            }
            Button("Sync Updates", systemImage: "arrow.triangle.2.circlepath") { Task { await desk.syncTask(item.id, in: model) } }
            Button("Resume Without Opening", systemImage: "play.circle") { Task { await desk.hold(item.id, resume: true) } }
            if item.isWaitingForResponse {
                Button("Mark as Paused", systemImage: "pause.circle") { Task { await desk.hold(item.id) } }
            } else {
                Button("Waiting for Response", systemImage: "ellipsis.bubble") { Task { await desk.hold(item.id, waiting: true) } }
            }
            if item.chatID == nil {
                Divider()
                Menu("Tag Studio or Project", systemImage: "tag") {
                    ForEach(desk.places.filter { $0.kind != "loose" }, id: \.self) { place in
                        Button {
                            Task { await desk.persistPlace(place, for: item.id) }
                        } label: {
                            Label(place.name, systemImage: DeskText.icon(place: place))
                        }
                    }
                }
                Button("Mark Done", systemImage: "checkmark.circle") { Task { await desk.markDone(item.id) } }
            }
        }
        .disabled(desk.busy.contains(item.id))
        .accessibilityElement(children: .contain)
        .deskFrame("held:\(item.id)")
    }
}

/// Combined goal line on a Desk card (what Shelby & the agent are working toward together).
private struct DeskGoalLine: View {
    let goal: String
    var quiet = false
    var edit: (() -> Void)? = nil

    var body: some View {
        let label = HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "target")
                .font(.caption.weight(.semibold))
                .foregroundStyle(quiet ? Color.metadata : Color.accentColor)
            Text("Goal: \(goal)")
                .font(.subheadline)
                .foregroundStyle(quiet ? Color.metadata : Color.primary.opacity(0.88))
                .lineLimit(3)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 8).padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 7)
                .fill(quiet ? Color.primary.opacity(0.03) : Color.accentColor.opacity(0.08))
        )
        if let edit {
            Button(action: edit) { label }
                .buttonStyle(.plain)
                .help("Combined goal for this task. Click to edit.")
        } else {
            label
        }
    }
}

/// Sheet for defining or updating a task's combined goal on the Mac Desk.
private struct DeskGoalEditorSheet: View {
    let title: String
    let initial: String
    let save: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Combined Goal", systemImage: "target").font(.headline)
            Text(title).font(.callout).foregroundStyle(.secondary).lineLimit(2)
            Text("Define what done looks like together for this task (not an autonomous agent prompt).")
                .font(.caption).foregroundStyle(.secondary)
            TextEditor(text: $text)
                .font(.body)
                .frame(minHeight: 84, maxHeight: 140)
                .padding(4)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .textBackgroundColor)))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.primary.opacity(0.14)))
                .focused($focused)
            HStack {
                if !initial.isEmpty {
                    Button("Clear Goal", role: .destructive) { save(""); dismiss() }
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") { save(text); dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 420)
        .onAppear { text = initial; focused = true }
    }
}

/// The always-on Desk's second line, shared wording with the phone's.
enum DeskWatchText {
    static func detail(_ watch: Companion.DeskWatch) -> String {
        var extra: [String] = []
        if watch.running || watch.pending > 0 { extra.append(watch.running ? "Updating the Desk…" : "\(watch.pending) waiting") }
        extra.append("\(watch.changesToday) change\(watch.changesToday == 1 ? "" : "s") today")
        if let next = watch.nextDigest {
            extra.append("digest " + (Calendar.current.isDateInToday(next) ? next.formatted(date: .omitted, time: .shortened)
                                       : next.formatted(.dateTime.weekday(.abbreviated).hour().minute())))
        }
        return extra.joined(separator: " · ")
    }
}

// MARK: - Desk Agents UI

private struct DeskAgentMetaLine: View {
    let name: String
    let note: String?
    let at: Date?

    var body: some View {
        let parts = [name, note.flatMap { $0.isEmpty ? nil : DeskStore.short($0, limit: 80) }, at.map { DeskText.ago($0) }].compactMap { $0 }
        Label(parts.joined(separator: " \u{00B7} "), systemImage: "person.crop.circle")
            .font(.caption2)
            .foregroundStyle(Color.metadata)
            .lineLimit(2)
    }
}

private struct DeskSuggestDoneBanner: View {
    let reason: String
    let markDone: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "checkmark.seal.fill").foregroundStyle(.green)
            Text(reason).font(.caption).foregroundStyle(.primary).lineLimit(2)
            Spacer(minLength: 4)
            Button("Mark Done", action: markDone)
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
                .tint(.green)
        }
        .padding(.horizontal, 8).padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.green.opacity(0.12)))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.green.opacity(0.35), lineWidth: 1))
    }
}

private struct DeskAgentsSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let desk: DeskModel
    let places: [Companion.DeskPlace]
    let onOpenChat: (UUID) -> Void
    let onOpenAutomations: (Companion.DeskAgent) -> Void

    @State private var adding = false
    @State private var editing: Companion.DeskAgent?
    @State private var migrating = false

    private var canMigrateLegacyUSAA: Bool {
        desk.agents.isEmpty && (try? ProjectAutomations.deskSourceRoutine(in: ProjectAutomations.load())) != nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Desk Agents").font(.title2.weight(.semibold))
                    Text("Scoped Agents keep your shared Desk organized without mixing accounts or rules.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button { adding = true } label: { Label("New Agent", systemImage: "plus") }
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(20)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if canMigrateLegacyUSAA {
                        HStack(spacing: 12) {
                            Image(systemName: "sparkles").font(.title3).foregroundStyle(Color.accentColor)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Migrate existing USAA Updates routine").font(.headline)
                                Text("Turns your current Desk source routine and memory into a scoped USA Archery Agent.")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button(migrating ? "Migrating…" : "Migrate") {
                                migrating = true
                                Task {
                                    _ = await desk.migrateUSAAUpdates()
                                    migrating = false
                                }
                            }
                            .disabled(migrating)
                            .buttonStyle(.borderedProminent)
                        }
                        .padding(14)
                        .background(RoundedRectangle(cornerRadius: 12).fill(Color.accentColor.opacity(0.10)))
                        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.accentColor.opacity(0.28), lineWidth: 1))
                    }

                    if desk.agents.isEmpty {
                        ContentUnavailableView {
                            Label("No Desk Agents yet", systemImage: "person.2")
                        } description: {
                            Text("Create an Agent for a Studio (like USA Archery or PlayCase), a project, or General work. Each gets its own chat, isolated memory, and automations.")
                        } actions: {
                            Button("New Agent") { adding = true }
                        }
                        .padding(.vertical, 32)
                    } else {
                        ForEach(desk.agents) { agent in
                            let running = agent.isRunning == true || desk.runningAgents.contains(agent.id)
                            HStack(alignment: .top, spacing: 12) {
                                DeskAgentAvatar(agent: agent, size: 34)
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(spacing: 8) {
                                        Text(agent.name).font(.headline)
                                        Text(agent.scopeLabel)
                                            .font(.caption2.weight(.medium))
                                            .foregroundStyle(.secondary)
                                            .padding(.horizontal, 7).padding(.vertical, 2)
                                            .background(Capsule().fill(Color.primary.opacity(0.07)))
                                        if !agent.enabled {
                                            Text("Paused").font(.caption2).foregroundStyle(.orange)
                                        }
                                    }
                                    let status = [
                                        agent.lastCheckedAt.map { "Checked \(DeskText.ago($0))" },
                                        agent.lastSummary,
                                        "\(agent.automationCount ?? 0) automation\((agent.automationCount ?? 0) == 1 ? "" : "s")"
                                    ].compactMap { $0 }.joined(separator: " \u{00B7} ")
                                    Text(status).font(.caption).foregroundStyle(Color.metadata)
                                }
                                Spacer(minLength: 8)
                                HStack(spacing: 6) {
                                    Button {
                                        Task { await desk.runAgent(agent.id) }
                                    } label: {
                                        if running { ProgressView().controlSize(.mini) }
                                        else { Text("Check now") }
                                    }
                                    .controlSize(.small)
                                    .disabled(running)
                                    Button("Automations") { onOpenAutomations(agent) }
                                        .controlSize(.small)
                                    Button("Chat") { onOpenChat(agent.sessionID) }
                                        .controlSize(.small)
                                        .buttonStyle(.borderedProminent)
                                    Button { editing = agent } label: { Image(systemName: "slider.horizontal.3") }
                                        .controlSize(.small)
                                        .help("Edit Agent settings and standing instructions")
                                }
                            }
                            .padding(14)
                            .background(RoundedRectangle(cornerRadius: 12).fill(Color.primary.opacity(0.04)))
                            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.10), lineWidth: 1))
                        }
                    }
                }
                .padding(20)
            }
        }
        .frame(width: 660, height: 500)
        .sheet(isPresented: $adding) {
            DeskAgentEditorSheet(existing: nil, initialPlace: nil, places: places, desk: desk)
                .environment(model)
        }
        .sheet(item: $editing) { agent in
            DeskAgentEditorSheet(existing: agent, initialPlace: nil, places: places, desk: desk)
                .environment(model)
        }
    }
}

private struct DeskAgentEditorSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let existing: Companion.DeskAgent?
    let initialPlace: Companion.DeskPlace?
    let places: [Companion.DeskPlace]
    let desk: DeskModel

    @State private var name = ""
    @State private var scopeChoice = "general"
    @State private var backend = ""
    @State private var instructions = ""
    @State private var enabled = true
    @State private var watchers: [Companion.DeskAgentWatcher] = []
    @State private var editingWatcher: Companion.DeskAgentWatcher?
    @State private var saving = false
    @State private var avatarImage: NSImage?
    @State private var pendingAvatarData: Data?
    @State private var pendingRemoveAvatar = false

    private var studioPlaces: [Companion.DeskPlace] { places.filter { $0.kind == "studio" && $0.id != nil } }
    private var projectFolders: [(name: String, folder: String)] {
        model.sidebarProjects.compactMap { s in s.record.projectFolder.map { (s.projectName, $0) } }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(existing == nil ? "New Desk Agent" : "Edit \(existing?.name ?? "Agent")")
                    .font(.title3.weight(.semibold))
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(saving ? "Saving…" : "Save") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(saving || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(18)
            Divider()
            Form {
                HStack(spacing: 14) {
                    ZStack {
                        if let avatarImage {
                            Image(nsImage: avatarImage)
                                .resizable()
                                .aspectRatio(contentMode: .fill)
                        } else {
                            Circle().fill(Color.accentColor.opacity(0.14))
                            Image(systemName: "person.crop.circle")
                                .font(.system(size: 24))
                                .foregroundStyle(Color.accentColor)
                        }
                    }
                    .frame(width: 52, height: 52)
                    .clipShape(Circle())
                    .overlay(Circle().strokeBorder(Color.primary.opacity(0.14), lineWidth: 1))

                    VStack(alignment: .leading, spacing: 4) {
                        Text("Profile picture").font(.subheadline.weight(.medium))
                        HStack(spacing: 8) {
                            Button("Choose Image…") { pickAvatarImage() }
                                .controlSize(.small)
                            if avatarImage != nil {
                                Button("Remove", role: .destructive) {
                                    avatarImage = nil
                                    pendingAvatarData = nil
                                    pendingRemoveAvatar = true
                                }
                                .controlSize(.small)
                            }
                        }
                    }
                }
                TextField("Name", text: $name, prompt: Text("e.g. USA Archery Agent"))
                Picker("Scope", selection: $scopeChoice) {
                    Text("General (all scopes)").tag("general")
                    if !studioPlaces.isEmpty {
                        Section("Studios") {
                            ForEach(studioPlaces) { place in
                                if let id = place.id?.uuidString {
                                    Text(place.name).tag("studio:\(id)")
                                }
                            }
                        }
                    }
                    if !projectFolders.isEmpty {
                        Section("Projects") {
                            ForEach(projectFolders, id: \.folder) { item in
                                Text(item.name).tag("project:\(item.folder)")
                            }
                        }
                    }
                }
                Picker("Model", selection: $backend) {
                    Text("Default").tag("")
                    ForEach(Backend.allCases) { item in
                        Text(item.label).tag(item.rawValue)
                    }
                }
                if existing != nil {
                    Toggle("Enabled", isOn: $enabled)
                }
                Section {
                    if watchers.isEmpty {
                        Text("No watchers yet. Add an email watcher so this Agent checks for new messages on your parameters and asks you what to do.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach($watchers) { $watcher in
                            HStack(alignment: .center, spacing: 10) {
                                Toggle("", isOn: $watcher.enabled)
                                    .labelsHidden()
                                    .toggleStyle(.switch)
                                    .controlSize(.mini)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(watcher.name)
                                        .font(.subheadline.weight(.medium))
                                    Text(watcher.summaryLine)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    if let problem = watcher.lastProblem, !problem.isEmpty {
                                        Text(problem)
                                            .font(.caption2)
                                            .foregroundStyle(.orange)
                                            .lineLimit(2)
                                    } else if let checked = watcher.lastCheckedAt {
                                        Text("Checked \(checked.formatted(.relative(presentation: .named)))")
                                            .font(.caption2)
                                            .foregroundStyle(.tertiary)
                                    }
                                }
                                Spacer(minLength: 4)
                                if let existing {
                                    Button("Check") {
                                        let wid = watcher.id
                                        Task { await desk.checkAgentWatchers(existing.id, watcherID: wid) }
                                    }
                                    .controlSize(.small)
                                }
                                Button("Edit") {
                                    editingWatcher = watcher
                                }
                                .controlSize(.small)
                                Button(role: .destructive) {
                                    let wid = watcher.id
                                    watchers.removeAll { $0.id == wid }
                                } label: {
                                    Image(systemName: "trash")
                                }
                                .buttonStyle(.borderless)
                                .help("Remove watcher")
                            }
                            .padding(.vertical, 2)
                        }
                    }
                    Button {
                        let fresh = Companion.DeskAgentWatcher.defaultOutlookEmail(
                            name: watchers.isEmpty ? "Email Watcher" : "Email Watcher \(watchers.count + 1)"
                        )
                        watchers.append(fresh)
                        editingWatcher = fresh
                    } label: {
                        Label("Add Watcher", systemImage: "plus")
                    }
                    .controlSize(.small)
                } header: {
                    Text("Watchers")
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text("Standing instructions (instructions.md)").font(.subheadline)
                    TextEditor(text: $instructions)
                        .font(.callout)
                        .frame(minHeight: 140)
                    Text("New cards from this Agent always land in To do waiting for you, and completed upstream items use Suggest Done.")
                        .font(.caption).foregroundStyle(Color.metadata)
                }
                if let existing {
                    HStack {
                        Spacer()
                        Button("Remove Agent", role: .destructive) {
                            Task {
                                await desk.deleteAgent(existing.id)
                                dismiss()
                            }
                        }
                    }
                }
            }
            .formStyle(.grouped)
        }
        .frame(width: 560, height: 640)
        .sheet(item: $editingWatcher) { draft in
            DeskAgentWatcherEditorSheet(watcher: draft) { updated in
                if let idx = watchers.firstIndex(where: { $0.id == updated.id }) {
                    watchers[idx] = updated
                } else {
                    watchers.append(updated)
                }
            }
        }
        .onAppear {
            if let existing {
                name = existing.name
                if existing.scopeKind == "studio", let sid = existing.scopeID { scopeChoice = "studio:\(sid)" }
                else if existing.scopeKind == "project", let fid = existing.scopeID { scopeChoice = "project:\(fid)" }
                else { scopeChoice = "general" }
                backend = existing.backend ?? ""
                instructions = existing.instructions ?? ""
                enabled = existing.enabled
                watchers = existing.watchers ?? []
                if let data = DeskMemory.forAgent(existing.id).readAvatar() {
                    avatarImage = NSImage(data: data)
                }
            } else if let initialPlace {
                name = "\(initialPlace.name) Agent"
                if initialPlace.kind == "studio", let sid = initialPlace.id?.uuidString {
                    scopeChoice = "studio:\(sid)"
                } else if initialPlace.kind == "project",
                          let folder = model.sidebarProjects.first(where: { $0.id == initialPlace.id || $0.projectName.caseInsensitiveCompare(initialPlace.name) == .orderedSame })?.record.projectFolder {
                    scopeChoice = "project:\(folder)"
                } else {
                    scopeChoice = "general"
                }
            }
        }
    }

    private func save() {
        saving = true
        let (kind, scopeID, label): (String, String?, String)
        if scopeChoice.hasPrefix("studio:") {
            let sid = String(scopeChoice.dropFirst("studio:".count))
            kind = "studio"
            scopeID = sid
            label = studioPlaces.first { $0.id?.uuidString == sid }?.name ?? name
        } else if scopeChoice.hasPrefix("project:") {
            let folder = String(scopeChoice.dropFirst("project:".count))
            kind = "project"
            scopeID = folder
            label = projectFolders.first { $0.folder == folder }?.name ?? URL(fileURLWithPath: folder).lastPathComponent
        } else {
            kind = "general"
            scopeID = nil
            label = "General"
        }
        Task {
            defer { saving = false }
            let targetID: UUID?
            if let existing {
                await desk.updateAgent(existing.id, .init(
                    name: name, scopeKind: kind, scopeID: scopeID, scopeLabel: label,
                    backend: backend.isEmpty ? "" : backend, enabled: enabled,
                    instructions: instructions, watchers: watchers
                ))
                targetID = existing.id
            } else {
                let created = await desk.createAgent(.init(
                    name: name, scopeKind: kind, scopeID: scopeID, scopeLabel: label,
                    backend: backend.isEmpty ? nil : backend,
                    instructions: instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : instructions,
                    watchers: watchers.isEmpty ? nil : watchers
                ))
                targetID = created?.id
            }
            if let targetID {
                if let data = pendingAvatarData {
                    await desk.setAgentAvatar(targetID, data: data)
                } else if pendingRemoveAvatar {
                    await desk.deleteAgentAvatar(targetID)
                }
            }
            dismiss()
        }
    }

    private func pickAvatarImage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.prompt = "Choose"
        guard panel.runModal() == .OK, let url = panel.url,
              let data = try? Data(contentsOf: url),
              let image = NSImage(data: data) else { return }
        avatarImage = image
        pendingAvatarData = data
        pendingRemoveAvatar = false
    }
}

private struct DeskAgentWatcherEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State var watcher: Companion.DeskAgentWatcher
    let onSave: (Companion.DeskAgentWatcher) -> Void

    @State private var useActiveHours = false
    @State private var startHour = 8
    @State private var endHour = 18
    @State private var vipText = ""
    @State private var ignoreText = ""
    @State private var keywordsText = ""

    private static let intervalChoices = [1, 3, 5, 10, 15, 30, 60]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Configure Watcher")
                    .font(.title3.weight(.semibold))
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Done") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(watcher.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(16)
            Divider()
            Form {
                Section("Source") {
                    TextField("Name", text: $watcher.name, prompt: Text("USA Archery Email"))
                    Toggle("Enabled", isOn: $watcher.enabled)
                    Picker("Source", selection: $watcher.kind) {
                        Text("Agent Browser (Outlook / Gmail)").tag("agentBrowserEmail")
                        Text("Apple Mail (local index)").tag("appleMail")
                    }
                    if watcher.kind == "agentBrowserEmail" {
                        HStack {
                            TextField("Inbox URL or site", text: $watcher.url, prompt: Text("https://outlook.cloud.microsoft/mail/inbox"))
                            Menu("Preset") {
                                Button("Outlook Web") { watcher.url = "https://outlook.cloud.microsoft/mail/inbox" }
                                Button("Gmail") { watcher.url = "https://mail.google.com/mail/u/0/#inbox" }
                                let saved = AgentBrowserClient.shared.savedSites
                                if !saved.isEmpty {
                                    Divider()
                                    ForEach(saved) { site in
                                        Button(site.name) { watcher.url = site.url }
                                    }
                                }
                            }
                            .fixedSize()
                        }
                    } else if watcher.kind == "appleMail" {
                        TextField("Account domain", text: $watcher.account, prompt: Text("usarchery.org"))
                    }
                    Picker("When new items arrive", selection: $watcher.mode) {
                        Text("Ask me in chat").tag("askInChat")
                        Text("Quiet triage to Desk").tag("quietTriage")
                    }
                }

                Section("Schedule") {
                    Picker("Check every", selection: $watcher.intervalMinutes) {
                        ForEach(Self.intervalChoices, id: \.self) { mins in
                            Text(mins == 1 ? "1 minute" : "\(mins) minutes").tag(mins)
                        }
                    }
                    Toggle("Weekdays only", isOn: $watcher.weekdaysOnly)
                    Toggle("Restrict active hours", isOn: $useActiveHours)
                    if useActiveHours {
                        HStack {
                            Picker("From", selection: $startHour) {
                                ForEach(0..<24, id: \.self) { h in Text(Self.hourLabel(h)).tag(h) }
                            }
                            Picker("To", selection: $endHour) {
                                ForEach(0..<24, id: \.self) { h in Text(Self.hourLabel(h)).tag(h) }
                            }
                        }
                    }
                }

                Section("Smart Filtering") {
                    Toggle("Smart filter", isOn: $watcher.smartFilter)
                    Text("Skips newsletters, receipts, calendar auto-replies, and automated notifications before messaging you.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Toggle("Unread emails only", isOn: $watcher.unreadOnly)
                    TextField("Always flag (VIP senders)", text: $vipText, prompt: Text("samantha@usarchery.org, ryan@usarchery.org"))
                    TextField("Always ignore (senders / domains)", text: $ignoreText, prompt: Text("noreply@, newsletter@"))
                    TextField("Only include keywords (optional)", text: $keywordsText, prompt: Text("invoice, urgent, proof"))
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Custom filter instructions").font(.caption).foregroundStyle(.secondary)
                        TextEditor(text: $watcher.filterPrompt)
                            .font(.callout)
                            .frame(minHeight: 72)
                    }
                }
            }
            .formStyle(.grouped)
        }
        .frame(width: 500, height: 610)
        .onAppear {
            if let s = watcher.activeStartHour, let e = watcher.activeEndHour {
                useActiveHours = true
                startHour = s
                endHour = e
            }
            vipText = watcher.vipSenders.joined(separator: ", ")
            ignoreText = watcher.ignoreSenders.joined(separator: ", ")
            keywordsText = watcher.includeKeywords.joined(separator: ", ")
        }
    }

    private func save() {
        var out = watcher
        if useActiveHours {
            out.activeStartHour = startHour
            out.activeEndHour = endHour
        } else {
            out.activeStartHour = nil
            out.activeEndHour = nil
        }
        out.vipSenders = Self.parseCSV(vipText)
        out.ignoreSenders = Self.parseCSV(ignoreText)
        out.includeKeywords = Self.parseCSV(keywordsText)
        onSave(out)
        dismiss()
    }

    private static func parseCSV(_ raw: String) -> [String] {
        raw.split(whereSeparator: { $0 == "," || $0 == "\n" })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private static func hourLabel(_ hour: Int) -> String {
        if hour == 0 { return "12 AM" }
        if hour < 12 { return "\(hour) AM" }
        if hour == 12 { return "12 PM" }
        return "\(hour - 12) PM"
    }
}

/// Circular profile picture for a Desk Agent on Mac, falling back to its scope icon.
struct DeskAgentAvatar: View {
    let agent: Companion.DeskAgent
    var size: CGFloat = 32

    private var iconName: String {
        agent.scopeKind == "studio" ? "paintpalette" : agent.scopeKind == "project" ? "folder" : "tray"
    }

    private var image: NSImage? {
        guard agent.avatarUpdatedAt != nil,
              let data = DeskMemory.forAgent(agent.id).readAvatar() else { return nil }
        return NSImage(data: data)
    }

    var body: some View {
        ZStack {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                Circle()
                    .fill((agent.enabled ? Color.accentColor : Color.secondary).opacity(0.14))
                Image(systemName: iconName)
                    .font(.system(size: size * 0.44, weight: .semibold))
                    .foregroundStyle(agent.enabled ? Color.accentColor : Color.secondary)
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .overlay(Circle().strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.75))
        .id("\(agent.id.uuidString)-\(agent.avatarUpdatedAt?.timeIntervalSince1970 ?? 0)")
    }
}


/// Top-level Mac sidebar for scoped Agents, kept separate from Projects, Studios, and Chats.
/// Selecting an Agent opens its live conversation in the main detail pane beside this list.
struct AgentsSidebar: View {
    @Environment(AppModel.self) private var model
    @AppStorage("macActivitySidebarCards") private var activityCards = true
    let search: String
    let menu: (ChatSession) -> AnyView

    @State private var adding = false
    @State private var editing: Companion.DeskAgent?
    @State private var viewingMemoryFor: Companion.DeskAgent?
    @State private var managingAutomationsFor: Companion.DeskAgent?
    @State private var migrating = false

    private var desk: DeskModel { .shared }

    private var knownPlaces: [Companion.DeskPlace] {
        if !desk.places.isEmpty { return desk.places }
        let studios = model.activeStudios.map { Companion.DeskPlace(kind: "studio", id: $0.id, name: $0.name, detail: $0.trimmedInstructions) }
        let projects = model.sidebarProjects.map { Companion.DeskPlace(kind: "project", id: $0.id, name: $0.projectName, detail: $0.record.brief) }
        return studios + projects
    }

    private var canMigrateLegacyUSAA: Bool {
        desk.agents.isEmpty && (try? ProjectAutomations.deskSourceRoutine(in: ProjectAutomations.load())) != nil
    }

    private var needle: String { search.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var visibleAgents: [Companion.DeskAgent] {
        guard !needle.isEmpty else { return desk.agents }
        return desk.agents.filter { agent in
            let sessionTitle = model.sessions.first(where: { $0.id == agent.sessionID })?.title ?? ""
            return agent.name.localizedCaseInsensitiveContains(needle)
                || agent.scopeLabel.localizedCaseInsensitiveContains(needle)
                || (agent.lastSummary?.localizedCaseInsensitiveContains(needle) ?? false)
                || sessionTitle.localizedCaseInsensitiveContains(needle)
        }
    }

    /// Fallback for Agent sessions present in AppModel before the Desk snapshot has loaded (or in unit tests).
    private var unlistedSessions: [ChatSession] {
        let knownSessionIDs = Set(desk.agents.map(\.sessionID))
        return model.sidebarAgents.filter { session in
            guard !knownSessionIDs.contains(session.id) else { return false }
            guard !needle.isEmpty else { return true }
            return session.title.localizedCaseInsensitiveContains(needle)
        }
    }

    private var scopeColors: [String: Color] {
        DeskScopeColor.assign(desk.agents.map(\.scopeLabel))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Text("Agents")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityAddTraits(.isHeader)
                let total = desk.agents.count + unlistedSessions.count
                if total > 0 {
                    Text("\(total)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
                Spacer()
                Button { adding = true } label: { Image(systemName: "plus") }
                    .buttonStyle(.borderless)
                    .help("New Agent")
                    .accessibilityLabel("New Agent")
                    .accessibilityIdentifier("agents-sidebar-add")
            }
            .padding(.horizontal, 14)
            .frame(height: 26)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    if canMigrateLegacyUSAA {
                        migrationBanner
                    }

                    if visibleAgents.isEmpty && unlistedSessions.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(needle.isEmpty ? "No Agents yet" : "No matching Agents")
                                .font(.callout.weight(.medium))
                                .foregroundStyle(.secondary)
                            if needle.isEmpty {
                                Text("Create a scoped Agent for a Studio, a project, or General work. Each keeps its own chat, memory, and automations.")
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                                Button { adding = true } label: { Label("New Agent", systemImage: "plus") }
                                    .controlSize(.small)
                                    .padding(.top, 2)
                            }
                        }
                        .padding(12)
                    } else {
                        ForEach(visibleAgents) { agent in
                            agentCard(agent)
                        }
                        ForEach(unlistedSessions) { session in
                            fallbackSessionRow(session)
                        }
                    }

                    // What's active and new, then pinned threads (Shelby, 2026-12-09), with the
                    // same cards and menus as Activity.
                    Divider().opacity(0.45).padding(.vertical, 6)
                    ActivitySidebar(search: search, cards: activityCards, underAgents: true, menu: menu)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
            }
            .accessibilityLabel("Agents")
            .accessibilityIdentifier("agents-sidebar")
        }
        .environment(\.deskScopeColors, scopeColors)
        .onAppear {
            desk.appeared()
            Task { await desk.loadPlaces() }
        }
        .onDisappear { desk.disappeared() }
        .sheet(isPresented: $adding) {
            DeskAgentEditorSheet(existing: nil, initialPlace: nil, places: knownPlaces, desk: desk)
                .environment(model)
        }
        .sheet(item: $editing) { agent in
            DeskAgentEditorSheet(existing: agent, initialPlace: nil, places: knownPlaces, desk: desk)
                .environment(model)
        }
        .sheet(item: $managingAutomationsFor) { agent in
            AutomationsSheet(projectFolder: nil, projectName: agent.name, agent: agent)
                .environment(model)
        }
        .sheet(item: $viewingMemoryFor) { agent in
            DeskAgentMemorySheet(agent: agent, desk: desk)
        }
    }

    private var migrationBanner: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "sparkles").foregroundStyle(Color.accentColor)
                Text("Migrate USAA Updates").font(.callout.weight(.semibold))
            }
            Text("Move your existing Desk source routine and memory into a scoped USA Archery Agent.")
                .font(.caption).foregroundStyle(.secondary)
            Button(migrating ? "Migrating…" : "Migrate") {
                migrating = true
                Task {
                    _ = await desk.migrateUSAAUpdates()
                    migrating = false
                }
            }
            .disabled(migrating)
            .controlSize(.small)
            .buttonStyle(.borderedProminent)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.accentColor.opacity(0.10)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.accentColor.opacity(0.28), lineWidth: 1))
    }

    private func agentCard(_ agent: Companion.DeskAgent) -> some View {
        let session = model.sessions.first(where: { $0.id == agent.sessionID })
        let selected = model.selectedID == agent.sessionID
        let running = agent.isRunning == true || desk.runningAgents.contains(agent.id) || session?.isRunning == true
        let waiting = session?.isWaitingOnYou == true
        let unread = Attention.shared.unread.contains(agent.sessionID) && !running

        return DeskAgentCardRow(
            agent: agent,
            session: session,
            desk: desk,
            selected: selected,
            running: running,
            waiting: waiting,
            unread: unread,
            onOpen: {
                if model.sessions.contains(where: { $0.id == agent.sessionID }) {
                    model.selectedID = agent.sessionID
                } else {
                    Task { await desk.openWhenListed(agent.sessionID, in: model) }
                }
            },
            onCheck: { Task { await desk.runAgent(agent.id) } },
            onMemory: { viewingMemoryFor = agent },
            onAutomations: { managingAutomationsFor = agent },
            onEdit: { editing = agent }
        )
        .contextMenu {
            Button("Check Now") { Task { await desk.runAgent(agent.id) } }
                .disabled(running)
            Button("Memory\u{2026}") { viewingMemoryFor = agent }
            Button("Automations\u{2026}") { managingAutomationsFor = agent }
            Button("Edit Agent\u{2026}") { editing = agent }
            if let session {
                Divider()
                menu(session)
            }
        }
        .accessibilityIdentifier("agent-sidebar-\(agent.id.uuidString)")
    }

    private func fallbackSessionRow(_ session: ChatSession) -> some View {
        let selected = model.selectedID == session.id
        return SidebarRow(session: session, shortcut: nil, compact: false, parentTags: [])
            .padding(.vertical, 6)
            .padding(.horizontal, 8)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(selected ? SessionMarks.selectedFill : Color.primary.opacity(0.045))
                    .needsYouBar(session.isWaitingOnYou)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(selected ? Color.accentColor.opacity(0.45) : Color.primary.opacity(0.09), lineWidth: 1)
            )
            .contentShape(Rectangle())
            .onTapGesture { model.selectedID = session.id }
            .contextMenu { menu(session) }
    }
}

/// Compact one-row Agent card for the Mac Agents sidebar: avatar + name/scope on the left,
/// hover-revealed tool icons (Memory, Automations, Settings) and an interactive status chip on the right.
private struct DeskAgentCardRow: View {
    @Environment(\.deskScopeColors) private var scopeColors
    let agent: Companion.DeskAgent
    let session: ChatSession?
    let desk: DeskModel
    let selected: Bool
    let running: Bool
    let waiting: Bool
    let unread: Bool
    let onOpen: () -> Void
    let onCheck: () -> Void
    let onMemory: () -> Void
    let onAutomations: () -> Void
    let onEdit: () -> Void

    @State private var hovered = false

    private var scopeTint: Color {
        DeskScopeColor.color(agent.scopeLabel, in: scopeColors)
    }

    private var scopeSubtitle: String? {
        let trimmed = agent.scopeLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.caseInsensitiveCompare(agent.name) != .orderedSame { return trimmed }
        return agent.scopeKind == "general" ? nil : agent.scopeKind.capitalized
    }

    private var lastCheckedAt: Date? {
        let watcherLatest = (agent.watchers ?? []).compactMap(\.lastCheckedAt).max()
        switch (agent.lastCheckedAt, watcherLatest) {
        case let (a?, b?): return max(a, b)
        case let (a?, nil): return a
        case let (nil, b?): return b
        case (nil, nil): return nil
        }
    }

    private var inlineFinding: String? {
        if !agent.enabled { return "Paused" }
        if let problem = (agent.watchers ?? []).first(where: { $0.enabled && !($0.lastProblem ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })?.lastProblem {
            return problem.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if waiting {
            if let waitingItem = desk.snapshot?.needsYou.first(where: { $0.chatID == agent.sessionID }) {
                let text = waitingItem.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { return text }
            }
            if let pending = session?.pendingRequests.last {
                switch pending.kind {
                case .questions: return "Question"
                case .approval: return pending.approvalStyle == .plan ? "Plan ready" : "Permission"
                default: break
                }
            }
        }
        return nil
    }

    var body: some View {
        let finding = inlineFinding
        HStack(spacing: 10) {
            ZStack(alignment: .bottomTrailing) {
                DeskAgentAvatar(agent: agent, size: 38)
                if waiting || unread {
                    Circle()
                        .fill(waiting ? Color.attention : Color.accentColor)
                        .frame(width: 10, height: 10)
                        .overlay(Circle().stroke(Color(nsColor: .windowBackgroundColor), lineWidth: 2))
                        .offset(x: 1, y: 1)
                }
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(agent.name)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                if scopeSubtitle != nil || finding != nil {
                    HStack(spacing: 4) {
                        if let scope = scopeSubtitle {
                            Text(scope)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(scopeTint)
                                .lineLimit(1)
                        }
                        if let finding {
                            if scopeSubtitle != nil {
                                Text("\u{00B7}")
                                    .font(.caption)
                                    .foregroundStyle(Color.metadata)
                            }
                            Text(finding)
                                .font(.caption.weight(agent.enabled ? .regular : .medium))
                                .foregroundStyle(!agent.enabled ? Color.orange : Color.metadata)
                                .lineLimit(1)
                        }
                    }
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 6) {
                if hovered {
                    HStack(spacing: 5) {
                        Button(action: onMemory) {
                            Image(systemName: "brain")
                                .font(.caption)
                                .frame(width: 18, height: 18)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(Color.metadata)
                        .help("View and edit \(agent.name) memory files")
                        .accessibilityLabel("Memory")
                        .accessibilityIdentifier("agent-memory-\(agent.id.uuidString)")

                        Button(action: onAutomations) {
                            Image(systemName: "clock.arrow.circlepath")
                                .font(.caption)
                                .frame(width: 18, height: 18)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(Color.metadata)
                        .help("Manage automations for \(agent.name)")
                        .accessibilityLabel("Automations")

                        Button(action: onEdit) {
                            Image(systemName: "slider.horizontal.3")
                                .font(.caption)
                                .frame(width: 18, height: 18)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(Color.metadata)
                        .help("Edit \(agent.name) settings and instructions")
                        .accessibilityLabel("Edit \(agent.name)")
                    }
                    .transition(.opacity)
                }

                statusChip
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(selected ? SessionMarks.selectedFill : Color.primary.opacity(hovered ? 0.065 : 0.045))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(
                    waiting ? Color.attention.opacity(0.65)
                        : selected ? Color.accentColor.opacity(0.45)
                        : Color.primary.opacity(hovered ? 0.16 : 0.09),
                    lineWidth: 1
                )
        )
        .contentShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
        .onTapGesture(perform: onOpen)
        .onHover { inside in
            withAnimation(.easeOut(duration: 0.14)) { hovered = inside }
        }
    }

    private var statusChip: some View {
        Button {
            if waiting { onOpen() } else { onCheck() }
        } label: {
            HStack(spacing: 4) {
                if waiting {
                    Text("Needs you")
                } else if running {
                    Text("Checking\u{2026}")
                    ActivitySpinner(color: .blue).frame(width: 9, height: 9)
                } else {
                    Text(hovered ? "Check now" : (lastCheckedAt.map { DeskText.ago($0) } ?? "Check"))
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 9.5, weight: .semibold))
                }
            }
            .font(.caption2.weight(.medium))
            .foregroundStyle(
                waiting ? Color.attention
                    : running ? Color.blue
                    : hovered ? Color.primary : Color.metadata
            )
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                Capsule().fill(
                    waiting ? Color.attention.opacity(0.16)
                        : running ? Color.blue.opacity(0.16)
                        : Color.primary.opacity(hovered ? 0.12 : 0.07)
                )
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(running)
        .fixedSize()
        .help(waiting ? "Open \(agent.name) — needs your attention" : running ? "\(agent.name) is checking now" : "Run \(agent.name)'s check now")
        .accessibilityLabel(waiting ? "\(agent.name) needs you" : running ? "Checking \(agent.name)" : "Check \(agent.name) now")
        .accessibilityIdentifier("agent-status-\(agent.id.uuidString)")
    }
}

/// Viewer and editor for an Agent's memory folder (`projects.md`, `instructions.md`, `index.md`, `reported.md`, and notes).
private struct DeskAgentMemorySheet: View {
    @Environment(\.dismiss) private var dismiss
    let agent: Companion.DeskAgent
    let desk: DeskModel

    @State private var memory: Companion.DeskAgentMemory?
    @State private var selectedPath: String?
    @State private var editing = false
    @State private var draft = ""
    @State private var loading = false
    @State private var saving = false

    private var selectedFile: Companion.DeskAgentMemoryFile? {
        guard let files = memory?.files else { return nil }
        if let selectedPath, let match = files.first(where: { $0.path == selectedPath }) { return match }
        return files.first
    }

    private func label(for path: String) -> String {
        switch path {
        case "projects.md": "Projects"
        case "instructions.md": "Instructions"
        case "index.md": "Index"
        case "reported.md": "Reported"
        default: path
        }
    }

    private func icon(for path: String) -> String {
        switch path {
        case "projects.md": "list.bullet.rectangle"
        case "instructions.md": "doc.text"
        case "index.md": "book.pages"
        case "reported.md": "clock.arrow.circlepath"
        default: "note.text"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "brain").font(.title3).foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(agent.name) Memory").font(.title3.weight(.semibold))
                    Text(agent.scopeLabel).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button { Task { await reload() } } label: { Image(systemName: "arrow.clockwise") }
                    .disabled(loading)
                    .help("Reload memory files")
                if let dir = memory?.directory {
                    Button("Reveal in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: dir)])
                    }
                }
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(16)
            Divider()

            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 4) {
                    if let files = memory?.files, !files.isEmpty {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 3) {
                                ForEach(files) { file in
                                    let isSelected = file.path == selectedFile?.path
                                    Button {
                                        selectedPath = file.path
                                        editing = false
                                        draft = file.content
                                    } label: {
                                        HStack(spacing: 8) {
                                            Image(systemName: icon(for: file.path))
                                                .font(.caption)
                                                .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                                                .frame(width: 16)
                                            VStack(alignment: .leading, spacing: 1) {
                                                Text(label(for: file.path))
                                                    .font(.callout.weight(isSelected ? .semibold : .regular))
                                                    .lineLimit(1)
                                                if label(for: file.path) != file.path {
                                                    Text(file.path).font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
                                                }
                                            }
                                            Spacer(minLength: 0)
                                        }
                                        .padding(.horizontal, 10).padding(.vertical, 7)
                                        .background(RoundedRectangle(cornerRadius: 8).fill(isSelected ? Color.accentColor.opacity(0.14) : Color.clear))
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(10)
                        }
                    } else if loading {
                        ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        Text("No memory files yet").font(.caption).foregroundStyle(.secondary).padding(14)
                        Spacer()
                    }
                }
                .frame(width: 200)
                .background(Color.primary.opacity(0.025))

                Divider()

                VStack(alignment: .leading, spacing: 0) {
                    if let file = selectedFile {
                        HStack(spacing: 8) {
                            Text(file.path).font(.headline.monospaced())
                            if let updated = file.updatedAt {
                                Text("Updated \(DeskText.ago(updated))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if editing {
                                Button("Cancel") {
                                    draft = file.content
                                    editing = false
                                }
                                Button(saving ? "Saving…" : "Save") { save(file.path) }
                                    .buttonStyle(.borderedProminent)
                                    .disabled(saving)
                                    .keyboardShortcut("s", modifiers: .command)
                            } else {
                                Button("Edit") {
                                    draft = file.content
                                    editing = true
                                }
                            }
                        }
                        .padding(.horizontal, 16).padding(.vertical, 10)
                        Divider()

                        if editing {
                            TextEditor(text: $draft)
                                .font(.system(.body, design: .monospaced))
                                .padding(12)
                        } else {
                            ScrollView {
                                let trimmed = file.content.trimmingCharacters(in: .whitespacesAndNewlines)
                                if trimmed.isEmpty {
                                    Text("Empty file").font(.callout).foregroundStyle(.secondary)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(16)
                                } else {
                                    MarkdownText(text: file.content)
                                        .textSelection(.enabled)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(16)
                                }
                            }
                        }
                    } else if loading {
                        ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        ContentUnavailableView("No Memory File Selected", systemImage: "brain")
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(width: 760, height: 540)
        .task { await reload() }
    }

    private func reload() async {
        loading = true
        defer { loading = false }
        if let loaded = await desk.agentMemory(agent.id, name: agent.name, scopeLabel: agent.scopeLabel) {
            memory = loaded
            if selectedPath == nil || !loaded.files.contains(where: { $0.path == selectedPath }) {
                selectedPath = loaded.files.first?.path
            }
            if !editing, let current = selectedFile { draft = current.content }
        }
    }

    private func save(_ path: String) {
        saving = true
        Task {
            defer { saving = false }
            if let updated = await desk.writeAgentMemory(agent.id, path: path, content: draft, name: agent.name, scopeLabel: agent.scopeLabel) {
                memory = updated
                editing = false
            }
        }
    }
}

/// The session a Desk card's task runs in, as its own card (Shelby, 2026-12-08): the sidebar's
/// card (icon, agent, title, time, queue and spinner); a click runs `open`.
private struct DeskSessionCard: View {
    let session: ChatSession
    let open: () -> Void
    var body: some View {
        ThreadCard(session: session, open: open)
            .accessibilityIdentifier("desk-session-card")
    }
}
