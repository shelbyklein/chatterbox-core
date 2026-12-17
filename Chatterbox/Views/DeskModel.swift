import AppKit
import Observation
import SwiftUI
import UniformTypeIdentifiers

struct DeskNeed: Identifiable, Equatable {
    var waiting: Companion.DeskWaiting
    /// An approval's command or files, shown under what it asks.
    var detail: String? = nil
    var id: UUID { waiting.id }
    /// Approvals and plans are answered here; questions and replies open the session.
    var canDecide: Bool { waiting.kind == "approval" || waiting.kind == "plan" || waiting.kind == "scope" }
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
    /// The columns, left to right: To do, Working, Ready, Waiting for response, Done.
    enum Section: String, CaseIterable, Identifiable {
        case todo = "To do"
        case working = "Working"
        case ready = "Ready"
        case waiting = "Waiting for response"
        case done = "Done"
        var id: String { key }
        /// For DeskDebug's frames ("section:working", "section:ready", ...).
        var key: String {
            switch self {
            case .todo: "todo"
            case .working: "working"
            case .ready: "ready"
            case .waiting: "waiting"
            case .done: "done"
            }
        }
        var empty: String {
            switch self {
            case .todo: "Nothing waiting to start."
            case .working: "Nothing actively running."
            case .ready: "Nothing ready to review."
            case .waiting: "Nothing waiting for a response."
            case .done: "Nothing completed this week."
            }
        }
        var help: String? {
            switch self {
            case .ready: "Work is finished for you to review, with a communication ready if needed."
            default: nil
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
    /// Ready, each with Unsilence. Not counted in Needs you.
    var silenced: [Companion.DeskWaiting] = []

    /// Mid-work approvals, plans, and questions pausing an active agent: shown at the top of Working.
    var workingNeedsYou: [DeskNeed] { needsYou.filter { $0.waiting.kind != "reply" } }
    /// Finished replies asking Shelby to review or confirm work / a drafted communication: shown at the top of Ready.
    var readyNeedsYou: [DeskNeed] { needsYou.filter { $0.waiting.kind == "reply" } }

    func count(_ section: Section) -> Int {
        switch section {
        case .todo: incoming.count
        case .working: workingNeedsYou.count + working.count
        case .ready: readyNeedsYou.count + ready.count
        case .waiting: onHold.count
        case .done: done.count
        }
    }
    var summary: String {
        Self.summary(needsYou: needsYou.count, incoming: incoming.count, working: working.count, ready: ready.count, waiting: onHold.count)
    }
    /// What needs acting on: the toolbar's Desk badge. Not what's ready to mark complete:
    /// nothing waits on that.
    var actionCount: Int { needsYou.count + incoming.count }

    /// The header's line: "2 need you · 1 to do · 2 working · 3 ready · 1 waiting".
    static func summary(needsYou: Int, incoming: Int, working: Int, ready: Int = 0, waiting: Int = 0) -> String {
        var parts: [String] = []
        if needsYou > 0 { parts.append("\(needsYou) need\(needsYou == 1 ? "s" : "") you") }
        if incoming > 0 { parts.append("\(incoming) to do") }
        if working > 0 { parts.append("\(working) working") }
        if ready > 0 { parts.append("\(ready) ready") }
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
    private(set) var snapshot: Companion.Desk? {
        didSet { syncAgentIndex(from: snapshot?.agents ?? []) }
    }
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
    /// Indexed agents updated only when the agents list actually changes, so unrelated Desk
    /// snapshot refreshes don't invalidate every sidebar row or thread card.
    private(set) var agentsByID: [UUID: Companion.DeskAgent] = [:]
    private(set) var agentsBySessionID: [UUID: Companion.DeskAgent] = [:]
    @ObservationIgnored private var indexedAgents: [Companion.DeskAgent] = []

    private func syncAgentIndex(from list: [Companion.DeskAgent]) {
        guard list != indexedAgents else { return }
        indexedAgents = list
        var byID: [UUID: Companion.DeskAgent] = [:]
        var bySession: [UUID: Companion.DeskAgent] = [:]
        byID.reserveCapacity(list.count)
        bySession.reserveCapacity(list.count)
        for agent in list {
            byID[agent.id] = agent
            bySession[agent.sessionID] = agent
        }
        agentsByID = byID
        agentsBySessionID = bySession
    }

    func agent(id: UUID) -> Companion.DeskAgent? {
        agentsByID[id]
    }

    func agent(for session: ChatSession) -> Companion.DeskAgent? {
        if let aid = session.record.agentID, let match = agentsByID[aid] { return match }
        return agentsBySessionID[session.id]
    }
    /// What last went wrong, shown under the header.
    var problem: String?
    /// The last request started (or continued) here: it runs in the background, with a note to open it.
    var startedNote: (name: String, chat: UUID, continued: Bool)?
    /// The service is older than the Desk: no requests until it restarts.
    private(set) var unsupported = false
    /// True on MacBook when Mac Studio (the Desk host) is currently unreachable over StudioLink.
    private(set) var studioOffline = false
    /// Approvals and plans answered here, hidden while the session catches up.
    private var answered: [UUID: Date] = [:]

    /// Where "desk" requests go: the background service unless a test gives its own.
    @ObservationIgnored var transport: Transport?
    @ObservationIgnored private var watchers = 0
    @ObservationIgnored private var refreshing: Task<Void, Never>?
    @ObservationIgnored private var refreshAgain = false
    @ObservationIgnored private var soon: Task<Void, Never>?
    @ObservationIgnored private var studioPollTask: Task<Void, Never>?

    /// True when this MacBook app routes Desk & Agents directly to Mac Studio over StudioLink.
    var usesStudioDesk: Bool {
        #if os(macOS) && !CHATTERBOX_HEADLESS
        transport == nil && Flavor.studioConfigured && !Flavor.onStudio
        #else
        false
        #endif
    }

    private static var studioCacheURL: URL {
        Flavor.current.dataDirectory.appendingPathComponent("studio-desk-cache.json")
    }

    init(snapshot: Companion.Desk? = nil, places: [Companion.DeskPlace] = [], transport: Transport? = nil) {
        self.snapshot = snapshot
        self.places = places
        self.transport = transport
        #if os(macOS) && !CHATTERBOX_HEADLESS
        if self.snapshot == nil, transport == nil, Flavor.studioConfigured, !Flavor.onStudio,
           let data = try? Data(contentsOf: Self.studioCacheURL),
           let cached = try? Companion.decoder.decode(Companion.Desk.self, from: data) {
            self.snapshot = cached
        }
        #endif
        syncAgentIndex(from: self.snapshot?.agents ?? [])
        #if !CHATTERBOX_HEADLESS
        DeskMemory.hubFolderResolver = { [weak self] agentID in
            guard let agent = self?.agents.first(where: { $0.id == agentID }) else { return nil }
            let catalog = (Hubs.lookup?() ?? Hubs.load()).filter { $0.archivedAt == nil }
            for scope in agent.effectiveScopes where scope.kind == "hub" {
                if let hid = scope.scopeID.flatMap(UUID.init(uuidString:)),
                   let match = catalog.first(where: { $0.id == hid }) {
                    return match.folder
                }
                if !scope.label.isEmpty,
                   let match = catalog.first(where: { $0.name.caseInsensitiveCompare(scope.label) == .orderedSame }) {
                    return match.folder
                }
            }
            return nil
        }
        #endif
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

    func runAgent(_ id: UUID, automationID: UUID? = nil, skillID: String? = nil) async {
        guard !runningAgents.contains(id) else { return }
        runningAgents.insert(id)
        defer { runningAgents.remove(id) }
        do {
            var body: [String: JSON] = ["action": "runAgent", "id": .string(id.uuidString)]
            if let automationID { body["automationID"] = .string(automationID.uuidString) }
            if let skillID, !skillID.isEmpty { body["skillID"] = .string(skillID) }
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

    /// Monotonic counter bumped whenever new Desk status-change tooltip events are queued.
    private(set) var updateSequence: Int = 0
    @ObservationIgnored private var pendingTooltipEvents: [DeskUpdateEvent] = []
    @ObservationIgnored private var previewIndex: Int = 0

    func enqueueTooltipEvents(_ events: [DeskUpdateEvent]) {
        guard !events.isEmpty else { return }
        pendingTooltipEvents.append(contentsOf: events)
        if pendingTooltipEvents.count > 6 {
            pendingTooltipEvents.removeFirst(pendingTooltipEvents.count - 6)
        }
        updateSequence += 1
    }

    func drainTooltipEvents() -> [DeskUpdateEvent] {
        guard !pendingTooltipEvents.isEmpty else { return [] }
        let out = pendingTooltipEvents
        pendingTooltipEvents.removeAll()
        return out
    }

    /// Triggers a realistic sample Desk status-change animation from the toolbar Desk icon.
    func triggerPreviewUpdate() {
        let samples: [DeskUpdateEvent] = [
            DeskUpdateEvent(
                title: "Update JCC career application forms",
                place: "SKD",
                fromStatus: .working,
                toStatus: .ready,
                detail: "Drafted reply to Justin and mapped all 6 career form endpoints.",
                isPreview: true
            ),
            DeskUpdateEvent(
                title: "USA Archery 2027 Symposium landing page",
                place: "USA Archery",
                fromStatus: .todo,
                toStatus: .working,
                detail: "Started from Desk — auditing schedule layout.",
                isPreview: true
            ),
            DeskUpdateEvent(
                title: "Confirm PlayCase Arcade App Store screenshots",
                place: "PlayCase",
                fromStatus: .working,
                toStatus: .needsYou,
                detail: "Ready for your pick between the two colorways.",
                isPreview: true
            ),
            DeskUpdateEvent(
                title: "Fix Activity sidebar CPU spike",
                place: "Chatterbox",
                fromStatus: .ready,
                toStatus: .done,
                detail: "Shipped to Mac and verified live.",
                isPreview: true
            ),
            DeskUpdateEvent(
                title: "Follow up on WPS hosting renewal",
                place: "SKD",
                fromStatus: .working,
                toStatus: .waiting,
                detail: "Waiting for response from client.",
                isPreview: true
            ),
            DeskUpdateEvent(
                title: "Audit Geekify plugin updates",
                place: "SKD",
                fromStatus: .working,
                toStatus: .working,
                detail: "Checked 4 staging plugins; WooCommerce needs minor template sync.",
                isPreview: true
            )
        ]
        let sample = samples[previewIndex % samples.count]
        previewIndex += 1
        enqueueTooltipEvents([sample])
    }

    /// The service's Desk as it is now (a reply, an event, or a test's stand-in).
    func load(_ desk: Companion.Desk) {
        let previous = snapshot
        snapshot = desk
        if studioOffline { studioOffline = false }
        if usesStudioDesk {
            let url = Self.studioCacheURL
            Task.detached(priority: .utility) {
                guard let data = try? Companion.encoder.encode(desk) else { return }
                try? data.write(to: url, options: .atomic)
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            }
        }
        if transport == nil {
            ToolScopes.agentParentScopesLookup = { [weak self] id in
                self?.agents.first { $0.id == id }.map { ToolScopes.agentParentScopes(for: $0) } ?? []
            }
        }
        let ids = Set(desk.incoming.map(\.id))
        if chosen.keys.contains(where: { !ids.contains($0) }) { chosen = chosen.filter { ids.contains($0.key) } }
        if let previous {
            let events = DeskUpdateDetector.diff(from: previous, to: desk)
            if !events.isEmpty {
                enqueueTooltipEvents(events)
            }
        }
    }

    private var canReachService: Bool { transport != nil || usesStudioDesk || (RuntimeClient.usesDaemon && RuntimeClient.shared.connected) }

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
    func appeared() {
        watchers += 1
        refresh()
        if usesStudioDesk, studioPollTask == nil {
            studioPollTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(8))
                    guard !Task.isCancelled, let self, self.watchers > 0 else { break }
                    self.refresh()
                }
                self?.studioPollTask = nil
            }
        }
    }
    func disappeared() {
        watchers = max(0, watchers - 1)
        if watchers == 0 {
            studioPollTask?.cancel()
            studioPollTask = nil
        }
    }

    /// From AppModel.runtimeEvent: every event the service sends the app.
    func runtimeEvent(_ event: RuntimeEvent) {
        if usesStudioDesk {
            if event.kind == "runtime.resync" || (watchers > 0 && ["chat.changed", "chat.created", "chat.deleted"].contains(event.kind)) {
                refreshSoon()
            }
            return
        }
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
        #if os(macOS) && !CHATTERBOX_HEADLESS
        if usesStudioDesk {
            do {
                let reply = try await StudioClient.shared.desk(.object(body), timeout: timeout)
                if studioOffline { studioOffline = false }
                return reply
            } catch {
                if let linkErr = error as? StudioLinkError {
                    if case .remote = linkErr {} else { studioOffline = true }
                }
                throw error
            }
        }
        #endif
        return try await RuntimeClient.shared.request("desk", body: .object(body), timeout: timeout)
    }

    private func note(_ error: Error, _ doing: String) {
        if usesStudioDesk, let linkErr = error as? StudioLinkError {
            if case .remote = linkErr {} else {
                studioOffline = true
                // When we have a cached Studio Desk snapshot, show the quiet offline banner instead of an error toast.
                if snapshot != nil && doing == "load the Desk" { return }
            }
        }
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
        let localByID = Dictionary(model.sessions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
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
        // Remote Desk needs (e.g. Mac Studio sessions when viewing Studio's Desk from MacBook).
        if usesStudioDesk {
            let remoteItems = snapshot?.needsYou ?? []
            for (idx, item) in remoteItems.enumerated() where localByID[item.chatID] == nil {
                guard !heldChats.contains(item.chatID), !waiting.contains(item.chatID) else { continue }
                let need = DeskNeed(waiting: item)
                guard !silencing.contains(need.silenceKey), !recentlyAnswered(item.id, now: now) else { continue }
                waiting.insert(item.chatID)
                // Preserve the Desk host's newest-first ordering among remote items.
                needs.append((now.addingTimeInterval(-Double(idx + 1)), need))
            }
        }
        needs.sort { $0.date == $1.date ? $0.need.id.uuidString < $1.need.id.uuidString : $0.date > $1.date }
        // Only threads carrying a task (all of them from a service older than tasks).
        let reviewing = Set((snapshot?.ready ?? []).filter { $0.draftTitle != nil }.map(\.id))
        var working = Attention.shared.workingChats(in: model).filter {
            !heldChats.contains($0.id) && !waiting.contains($0.id) && (carried == nil || carried?[$0.id] != nil)
                && ($0.isRunning || !reviewing.contains($0.id))
        }.map { session in
            let name = CompanionMapper.heading(session)
            return Companion.DeskWorking(id: session.id, title: name.title, place: Self.placeName(of: session, in: model), subtitle: name.subtitle,
                                         activity: session.lastActionSummary, since: session.record.turnStartedAt,
                                         task: carried?[session.id]?.id, taskText: carried?[session.id]?.text,
                                         goal: carried?[session.id]?.goal)
        }
        let all = Dictionary(model.sessions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        // Draft revisions can be Working even while the linked thread is idle.
        let local = Set(working.map(\.id))
        working += (snapshot?.working ?? []).filter { item in
            !local.contains(item.id) && !waiting.contains(item.id) && !heldChats.contains(item.id)
                && all[item.id]?.record.archivedAt == nil && (carried == nil || carried?[item.id] != nil)
        }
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
        let kind = item.kind == .questions ? "questions" : item.approvalStyle == .plan ? "plan" : item.approvalStyle == .scope ? "scope" : "approval"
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

    /// The toolbar's Desk badge: counts what needs acting on (pending requests, replies asking
    /// you something, and incoming requests) without building all five DeskSections or sorting.
    func badgeCount(in model: AppModel, now: Date = Date()) -> Int {
        let snap = snapshot
        var count = snap?.incoming.count ?? 0

        let active = model.activeSessions
        let replies = snap?.needsYou.filter { $0.kind == "reply" } ?? []
        let hasPendingCandidate = active.contains { !$0.pendingRequests.isEmpty }
        let hasRemoteNeeds = !(snap?.needsYou.isEmpty ?? true)
        guard hasPendingCandidate || !replies.isEmpty || hasRemoteNeeds else { return count }

        let followedSet: Set<UUID>? = snap?.followed.map(Set.init)
        let carryingSet: Set<UUID> = {
            guard followedSet != nil, let linked = snap?.linked else { return [] }
            var ids = Set<UUID>()
            for task in linked where task.completedAt == nil && !unlinking.contains(task.id) {
                ids.insert(task.chatID)
            }
            return ids
        }()
        var sessionByID: [UUID: ChatSession]?
        func isOnDesk(_ session: ChatSession) -> Bool {
            guard let followedSet else { return true }
            var current: ChatSession? = session
            for _ in 0..<4 {
                guard let here = current else { return false }
                if carryingSet.contains(here.id) || followedSet.contains(here.id) { return true }
                guard let parent = here.record.sidequestOf ?? here.record.workOf ?? here.record.sidechatOf,
                      parent != here.id else { return false }
                if sessionByID == nil {
                    sessionByID = Dictionary(model.sessions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                }
                current = sessionByID?[parent]
            }
            return false
        }

        let heldChats = Set((snap?.onHold ?? []).compactMap(\.chatID))
        let silenced = Set((snap?.silenced ?? []).filter { $0.kind != "reply" }.map(\.id))
        var waiting = Set<UUID>()

        if hasPendingCandidate {
            for session in active where !heldChats.contains(session.id) {
                let pending = session.pendingRequests
                guard !pending.isEmpty, isOnDesk(session) else { continue }
                waiting.insert(session.id)
                if pending.contains(where: { item in
                    !recentlyAnswered(item.id, now: now) && !silenced.contains(item.id)
                        && !silencing.contains(DeskNeed.silenceKey(chatID: session.id, id: item.id))
                }) {
                    count += 1
                }
            }
        }

        if !replies.isEmpty {
            let activeByID: [UUID: ChatSession]? = replies.count > 4
                ? Dictionary(active.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                : nil
            for reply in replies {
                let session = activeByID?[reply.chatID] ?? active.first { $0.id == reply.chatID }
                guard let session,
                      !session.isRunning,
                      !waiting.contains(session.id),
                      isOnDesk(session) else { continue }
                waiting.insert(session.id)
                let key = DeskNeed.silenceKey(chatID: reply.chatID, id: reply.id, reply: reply.text)
                guard !silencing.contains(key) else { continue }
                count += 1
            }
        }

        if usesStudioDesk, let remoteNeeds = snap?.needsYou, !remoteNeeds.isEmpty {
            let localIDs = Set(model.sessions.map(\.id))
            for item in remoteNeeds where !localIDs.contains(item.chatID) {
                guard !heldChats.contains(item.chatID), !waiting.contains(item.chatID) else { continue }
                let key = DeskNeed.silenceKey(chatID: item.chatID, id: item.id, reply: item.kind == "reply" ? item.text : nil)
                guard !silencing.contains(key), !recentlyAnswered(item.id, now: now) else { continue }
                waiting.insert(item.chatID)
                count += 1
            }
        }

        return count
    }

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
        if model.sessions.contains(where: { $0.id == chatID }) {
            #if os(macOS) && !CHATTERBOX_HEADLESS
            if StudioClient.shared.inChats { StudioClient.shared.leave() }
            #endif
            model.showingHome = false
            model.showingSettings = false
            model.selectedID = chatID
            return
        }
        #if os(macOS) && !CHATTERBOX_HEADLESS
        let isRemote = usesStudioDesk
            || StudioClient.shared.directory.contains(where: { $0.chat == chatID })
            || agentsBySessionID[chatID] != nil
        if isRemote {
            model.showingHome = false
            model.showingSettings = false
            model.showingArchive = false
            model.selectedID = nil
            if !model.showingAgentsSidebar && !model.showingChatsSidebar {
                model.showView(agentsBySessionID[chatID] != nil ? .agents : .chats)
            }
            StudioClient.shared.openRemoteThread(chatID)
        }
        #endif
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
        return places + [Companion.DeskPlace(kind: "loose", id: nil, name: "Loose session", detail: "Not in a Hub or project")]
    }

    /// The started session's id from start's reply: a ChatDetail (its summary's id), or
    /// just the id.
    static func startedSessionID(_ result: JSON) -> UUID? {
        let candidates: [JSON?] = [result["summary"]?["id"], result["chatID"], result["id"], result["chat"]?["id"], result]
        return candidates.lazy.compactMap { $0?.string.flatMap(UUID.init(uuidString:)) }.first
    }

    /// Opens the session once the app has it (a new one arrives with the next list update).
    func openWhenListed(_ id: UUID, in model: AppModel, timeout: Duration = .seconds(15)) async {
        if usesStudioDesk, !model.sessions.contains(where: { $0.id == id }) {
            open(id, in: model)
            return
        }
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
        case "scope": "square.stack"
        case "questions": "questionmark.bubble.fill"
        case "reply": "text.bubble.fill"
        default: "hand.raised.fill"
        }
    }

    /// One word per kind, as the phone and the session's cards say it.
    static func label(kind: String) -> String {
        switch kind {
        case "plan": "Plan"
        case "scope": "Scope Change"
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

extension View {
    func deskFrame(_ key: String) -> some View {
        #if DEBUG
        return onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { DeskDebug.frames[key] = $0 }
        #else
        return self
        #endif
    }
}
