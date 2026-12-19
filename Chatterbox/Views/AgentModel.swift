import Foundation
import Observation
import SwiftUI

/// Client-side state and actions for Hub Agents (`agents` daemon RPC + Mac Studio StudioLink routing).
@Observable @MainActor
final class AgentModel {
    static let shared = AgentModel()
    typealias Transport = @MainActor (_ body: JSON, _ timeout: Duration) async throws -> JSON

    private(set) var snapshot: Companion.AgentsSnapshot? {
        didSet { syncAgentIndex(from: snapshot?.agents ?? []) }
    }
    /// Available Hubs, Studios, and Projects for scope pickers (`action: "places"`).
    private(set) var places: [Companion.AgentScope] = []
    private(set) var loadingPlaces = false
    private(set) var runningAgents: Set<UUID> = []

    var agents: [Companion.Agent] { snapshot?.agents ?? [] }
    private(set) var agentsByID: [UUID: Companion.Agent] = [:]
    private(set) var agentsBySessionID: [UUID: Companion.Agent] = [:]
    @ObservationIgnored private var indexedAgents: [Companion.Agent] = []

    var problem: String?
    private(set) var unsupported = false
    private(set) var studioOffline = false

    @ObservationIgnored var transport: Transport?
    @ObservationIgnored private var watchers = 0
    @ObservationIgnored private var refreshing: Task<Void, Never>?
    @ObservationIgnored private var refreshAgain = false
    @ObservationIgnored private var soon: Task<Void, Never>?
    @ObservationIgnored private var studioPollTask: Task<Void, Never>?

    /// True when this MacBook app routes Agents directly to Mac Studio over StudioLink.
    var usesStudioAgents: Bool {
        #if os(macOS) && !CHATTERBOX_HEADLESS
        transport == nil && Flavor.studioConfigured && !Flavor.onStudio
        #else
        false
        #endif
    }

    private static var studioCacheURL: URL {
        Flavor.current.dataDirectory.appendingPathComponent("studio-agents-cache.json")
    }

    init(snapshot: Companion.AgentsSnapshot? = nil, places: [Companion.AgentScope] = [], transport: Transport? = nil) {
        self.snapshot = snapshot
        self.places = places
        self.transport = transport
        #if os(macOS) && !CHATTERBOX_HEADLESS
        if self.snapshot == nil, transport == nil, Flavor.studioConfigured, !Flavor.onStudio,
           let data = try? Data(contentsOf: Self.studioCacheURL),
           let cached = try? Companion.decoder.decode(Companion.AgentsSnapshot.self, from: data) {
            self.snapshot = cached
        }
        #endif
        syncAgentIndex(from: self.snapshot?.agents ?? [])
        #if !CHATTERBOX_HEADLESS
        AgentMemory.hubFolderResolver = { [weak self] agentID in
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

    private func syncAgentIndex(from list: [Companion.Agent]) {
        guard list != indexedAgents else { return }
        indexedAgents = list
        var byID: [UUID: Companion.Agent] = [:]
        var bySession: [UUID: Companion.Agent] = [:]
        byID.reserveCapacity(list.count)
        bySession.reserveCapacity(list.count)
        for agent in list {
            byID[agent.id] = agent
            bySession[agent.sessionID] = agent
        }
        agentsByID = byID
        agentsBySessionID = bySession
    }

    func agent(id: UUID) -> Companion.Agent? {
        agentsByID[id]
    }

    func agent(for session: ChatSession) -> Companion.Agent? {
        if let aid = session.record.agentID, let match = agentsByID[aid] { return match }
        return agentsBySessionID[session.id]
    }

    // MARK: - Loading & Lifecycle

    func load(_ snap: Companion.AgentsSnapshot) {
        snapshot = snap
        if studioOffline { studioOffline = false }
        if usesStudioAgents {
            let url = Self.studioCacheURL
            Task.detached(priority: .utility) {
                guard let data = try? Companion.encoder.encode(snap) else { return }
                try? data.write(to: url, options: .atomic)
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            }
        }
        if transport == nil {
            ToolScopes.agentParentScopesLookup = { [weak self] id in
                self?.agents.first { $0.id == id }.map { ToolScopes.agentParentScopes(for: $0) } ?? []
            }
        }
    }

    private var canReachService: Bool {
        transport != nil || usesStudioAgents || (RuntimeClient.usesDaemon && RuntimeClient.shared.connected)
    }

    func refresh() {
        guard canReachService, !unsupported else { return }
        guard refreshing == nil else { refreshAgain = true; return }
        refreshing = Task { [weak self] in
            guard let self else { return }
            repeat {
                refreshAgain = false
                do {
                    load(try await send(["action": "get"]).decode(Companion.AgentsSnapshot.self))
                    if problem != nil, !unsupported { problem = nil }
                } catch { note(error, "load Agents") }
            } while refreshAgain && !unsupported
            refreshing = nil
        }
    }

    func appeared() {
        watchers += 1
        refresh()
        if usesStudioAgents, studioPollTask == nil {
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

    func runtimeEvent(_ event: RuntimeEvent) {
        if usesStudioAgents {
            if event.kind == "runtime.resync" || (watchers > 0 && ["chat.changed", "chat.created", "chat.deleted"].contains(event.kind)) {
                refreshSoon()
            }
            return
        }
        switch event.kind {
        case "agents.changed":
            if let snap = try? event.payload?.decode(Companion.AgentsSnapshot.self) { load(snap) } else { refresh() }
        case "runtime.resync":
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

    func loadPlaces() async {
        guard canReachService, !loadingPlaces, !unsupported else { return }
        loadingPlaces = true
        defer { loadingPlaces = false }
        do { places = try await send(["action": "places"]).decode([Companion.AgentScope].self) }
        catch { note(error, "load available scopes") }
    }

    // MARK: - Agent Actions

    @discardableResult
    func createAgent(_ request: Companion.AgentCreateRequest) async -> Companion.Agent? {
        do {
            var body = (try JSON.value(request)).object ?? [:]
            body["action"] = .string("createAgent")
            let reply = try await send(body)
            load(try reply.decode(Companion.AgentsSnapshot.self))
            problem = nil
            return try? reply["agent"]?.decode(Companion.Agent.self)
        } catch { note(error, "create the Agent"); return nil }
    }

    func updateAgent(_ id: UUID, _ request: Companion.AgentUpdateRequest) async {
        do {
            var body = (try JSON.value(request)).object ?? [:]
            body["action"] = .string("updateAgent")
            body["id"] = .string(id.uuidString)
            load(try await send(body).decode(Companion.AgentsSnapshot.self))
            problem = nil
        } catch { note(error, "update the Agent") }
    }

    func deleteAgent(_ id: UUID) async {
        do {
            load(try await send(["action": "deleteAgent", "id": .string(id.uuidString)]).decode(Companion.AgentsSnapshot.self))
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
            load(try await send(body).decode(Companion.AgentsSnapshot.self))
            problem = nil
        } catch { note(error, "run the Agent") }
    }

    func checkAgentWatchers(_ id: UUID, watcherID: UUID? = nil) async {
        do {
            var body: [String: JSON] = ["action": "checkAgentWatchers", "id": .string(id.uuidString)]
            if let watcherID { body["watcherID"] = .string(watcherID.uuidString) }
            load(try await send(body).decode(Companion.AgentsSnapshot.self))
            problem = nil
        } catch { note(error, "check the Agent's watchers") }
    }

    func agentMemory(_ id: UUID, name: String? = nil, scopeLabel: String? = nil) async -> Companion.AgentMemory? {
        if canReachService {
            do {
                let reply = try await send(["action": "agentMemory", "id": .string(id.uuidString)])
                problem = nil
                return try reply.decode(Companion.AgentMemory.self)
            } catch {
                note(error, "load Agent memory")
            }
        }
        let memory = AgentMemory.forAgent(id)
        return Companion.AgentMemory(
            agentID: id,
            directory: memory.directory.path,
            files: memory.listFiles(agentName: name, scopeLabel: scopeLabel)
        )
    }

    func writeAgentMemory(_ id: UUID, path: String, content: String, name: String? = nil, scopeLabel: String? = nil) async -> Companion.AgentMemory? {
        if canReachService {
            do {
                let reply = try await send([
                    "action": "writeAgentMemory",
                    "id": .string(id.uuidString),
                    "path": .string(path),
                    "content": .string(content)
                ])
                problem = nil
                return try reply.decode(Companion.AgentMemory.self)
            } catch {
                note(error, "save Agent memory")
                return nil
            }
        }
        let memory = AgentMemory.forAgent(id)
        do {
            try memory.writeFile(relativePath: path, content: content, agentName: name, scopeLabel: scopeLabel)
            return Companion.AgentMemory(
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
                load(try await send(["action": "setAgentAvatar", "id": .string(id.uuidString), "data": .string(data.base64EncodedString())]).decode(Companion.AgentsSnapshot.self))
                problem = nil
            } catch { note(error, "update profile picture") }
            return
        }
        do {
            try AgentStore.shared.setAgentAvatar(id, data: data)
            load(AgentStore.shared.snapshot())
        } catch {
            note(error, "update profile picture")
        }
    }

    func deleteAgentAvatar(_ id: UUID) async {
        if canReachService {
            do {
                load(try await send(["action": "deleteAgentAvatar", "id": .string(id.uuidString)]).decode(Companion.AgentsSnapshot.self))
                problem = nil
            } catch { note(error, "remove profile picture") }
            return
        }
        do {
            try AgentStore.shared.deleteAgentAvatar(id)
            load(AgentStore.shared.snapshot())
        } catch {
            note(error, "remove profile picture")
        }
    }

    func adoptAutomation(_ automationID: UUID, agentID: UUID) async {
        do {
            load(try await send([
                "action": "adoptAutomation",
                "automationID": .string(automationID.uuidString),
                "agentID": .string(agentID.uuidString)
            ]).decode(Companion.AgentsSnapshot.self))
            problem = nil
        } catch { note(error, "assign automation to Agent") }
    }

    // MARK: - Navigation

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
        let isRemote = usesStudioAgents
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

    // MARK: - Transport

    private func send(_ body: [String: JSON], timeout: Duration = .seconds(15)) async throws -> JSON {
        if let transport { return try await transport(.object(body), timeout) }
        #if os(macOS) && !CHATTERBOX_HEADLESS
        if usesStudioAgents {
            do {
                let reply = try await StudioClient.shared.agents(.object(body), timeout: timeout)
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
        return try await RuntimeClient.shared.request("agents", body: .object(body), timeout: timeout)
    }

    private func note(_ error: Error, _ doing: String) {
        let message = error.localizedDescription
        if message == "unsupported_operation" {
            unsupported = true
            problem = "Restart Chatterbox\u{2019}s background service to update Agents."
        } else {
            problem = "Couldn\u{2019}t \(doing): \(message)"
        }
    }
}

/// Shared formatting helpers for approval banners and agent timestamps on Mac.
enum ApprovalContext {
    static func context(title: String, place: String?, subtitle: String?) -> String {
        [place.flatMap { $0 == title ? nil : $0 }, title, subtitle].compactMap { $0 }.joined(separator: " \u{203A} ")
    }

    @MainActor static func placeName(of session: ChatSession, in model: AppModel) -> String? {
        func own(_ session: ChatSession) -> String? {
            if let studio = model.studio(for: session) { return studio.name }
            if let hubID = session.record.hubID, let hub = model.hub(hubID) { return hub.name }
            if session.record.projectFolder != nil { return session.projectName }
            return nil
        }
        if let place = own(session) { return place }
        if let parentID = session.record.sidechatOf ?? session.record.sidequestOf,
           let parent = model.sessions.first(where: { $0.id == parentID }) { return own(parent) }
        return session.record.sidechatProjectFolder.map { ($0 as NSString).lastPathComponent }
    }

    @MainActor static func context(of session: ChatSession, in model: AppModel) -> String {
        let name = CompanionMapper.heading(session)
        return context(title: name.title, place: placeName(of: session, in: model), subtitle: name.subtitle)
    }

    /// "5m ago", "just now".
    static func ago(_ date: Date, now: Date = Date()) -> String {
        let age = ShortAge.string(since: date, now: now)
        return age.isEmpty || age == "now" ? "just now" : "\(age) ago"
    }
}
