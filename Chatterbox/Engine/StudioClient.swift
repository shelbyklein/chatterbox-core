#if os(macOS) && !CHATTERBOX_HEADLESS
import Foundation
import Observation

/// Separate from AppModel, its local sessions and the local outbox. Nothing
/// entered here is routed by the current selection on the MacBook.
@Observable @MainActor
final class StudioClient {
    static let shared = StudioClient(cache: Flavor.current.directoryCache)
    private let cache: URL?
    private(set) var directory: [ThreadListing] = []
    private(set) var directoryError: String?
    var inChats = false
    private var loadingDirectory = false

    private func updateDirectory(_ rows: [StudioThread]) async {
        if directoryError != nil {
            Flavor.current.threadLinkStatus("Connected", component:"client")
            directoryError = nil
        }
        let entries = rows.map { row in
            ThreadListing(computer: Flavor.otherComputer, label: Flavor.otherComputer,
                          chat: row.id, title: row.title, backend: row.backend, date: row.record.updatedAt,
                          running: row.running, waiting: row.waiting, category: row.record.chatCategoryID, tags: row.record.tags,
                          agentID: row.record.assistantID, place: row.place)
        }
        await saveDirectory(entries)
    }

    private func saveDirectory(_ entries: [ThreadListing]) async {
        guard entries != directory else { return }
        directory = entries
        // Only cache navigation metadata. Never put peer records into the
        // local conversation store, outbox, or workspace sync.
        guard let cache else { return }
        let ok = await Task.detached(priority: .utility) { () -> Bool in
            guard let data = try? JSONEncoder().encode(entries) else { return false }
            do {
                try data.write(to: cache, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: cache.path)
                return true
            } catch {
                return false
            }
        }.value
        if !ok {
            Flavor.current.threadLinkStatus("Could not cache the directory", component:"client")
        }
    }

    /// The other Mac's version when it was last reached (AppVersion.text), kept across launches.
    private(set) var peerVersion: String?
    private func noteVersion(_ version: String?) {
        guard let version, version != peerVersion else { return }
        peerVersion = version
        defaults.set(version, forKey: namespace + "version")
    }

    func refreshDirectory() async {
        guard !active, !loadingDirectory else { return }
        loadingDirectory = true
        defer { loadingDirectory = false }
        let visit = generation
        let connection = link ?? makeLink()
        link = connection
        do {
            let snapshot = try await connection.snapshot(selected:nil, knownRevision:nil, limit:40)
            guard visit == generation && !active && !Task.isCancelled else { return }
            noteVersion(snapshot.version)
            await updateDirectory(snapshot.threads)
        } catch {
            guard visit == generation && !active && !Task.isCancelled else { return }
            let message = error.localizedDescription
            if directoryError != message { directoryError = message }
            Flavor.current.threadLinkStatus("Directory unavailable: " + message, component:"client")
        }
    }

    func openFromDirectory(_ id: UUID) {
        guard directory.contains(where: { $0.chat == id }) else { return }
        openRemoteThread(id)
    }

    /// Opens a thread hosted on the peer Mac (e.g. a Studio-owned Agent or Desk task session)
    /// directly in the embedded StudioWorkspace beside the current sidebar.
    func openRemoteThread(_ id: UUID) {
        if !inChats { showDetails = false }
        inChats = true
        if active, selected == id { return }
        if !active { enter() }
        // A cached title may be offline or no longer exist. Never open a
        // different thread in its place, including one with the same local ID.
        assignSelection(id)
        if !threads.contains(where: { $0.id == id }) {
            Task { await refresh(force: true) }
        }
    }

    /// Sends one Agents RPC directly to Mac Studio over the existing pinned StudioLink tunnel.
    func agents(_ body: JSON, timeout: Duration = .seconds(15)) async throws -> JSON {
        let connection = link ?? makeLink()
        link = connection
        return try await connection.agents(body, timeout: timeout)
    }

    /// The other Mac's doodles, over the same connection (Doodles.swift).
    func doodles(_ body: JSON) async throws -> JSON {
        let connection = link ?? makeLink()
        link = connection
        return try await connection.doodles(body)
    }
    struct Draft: Codable, Equatable {
        var text = ""
        var pending: UUID?
    }
    private(set) var active = false
    private(set) var connected = false
    private(set) var lastRefresh: Date?
    private(set) var problem: String?
    private(set) var threads: [StudioThread] = []
    private(set) var detail: StudioThread?
    private(set) var catalog: StudioCatalog?
    private(set) var pressure: StudioReading?
    private(set) var selected: UUID?
    private(set) var sending: UUID?
    private(set) var draft = Draft()
    private(set) var limit = 100
    var showDetails = true
    var message: String?
    @ObservationIgnored private var link: (any StudioTransport)?
    @ObservationIgnored private let makeLink: () -> any StudioTransport
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var refreshing: UUID?
    @ObservationIgnored private var drafts: [String: Draft] = [:]
    @ObservationIgnored private var pendingDraftWrites: [String: Draft] = [:]
    @ObservationIgnored private var draftSaveTask: Task<Void, Never>?

    init(defaults: UserDefaults = .standard, cache: URL? = nil, makeLink: @escaping () -> any StudioTransport = { StudioLink() }) {
        self.defaults = defaults
        self.cache = cache
        if let cache, let data = try? Data(contentsOf:cache),
           let rows = try? JSONDecoder().decode([ThreadListing].self, from:data) {
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: cache.path)
            directory = rows.filter { $0.computer == Flavor.otherComputer }
            directoryError = "Checking connection…"
        }
        self.makeLink = makeLink
        peerVersion = defaults.string(forKey: namespace + "version")
    }
    private var namespace: String { "\(Flavor.current.appBundleID).studio.\(Flavor.studioDestination)." }
    var selectedTitle: String? { current?.title ?? directory.first { $0.chat == selected }?.title }
    var current: StudioThread? { threads.first { $0.id == selected } }
    var status: String { connected ? "Connected" : problem == nil ? "Connecting…" : "Offline" }
    var canSend: Bool {
        let text = draft.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return active && connected && current?.available == true && detail?.id == selected &&
            sending == nil && draft.pending == nil && !text.isEmpty && !text.hasPrefix("!") && text.utf8.count <= 16000
    }

    func enter() {
        guard !active else { return }
        if link == nil { link = makeLink() }
        generation = UUID()
        problem = nil
        selected = defaults.string(forKey: namespace + "selection").flatMap(UUID.init(uuidString:))
        draft = selected.map(load) ?? Draft()
        active = true
    }

    func leave() {
        flushDrafts()
        let previous = inChats ? nil : link
        active = false
        generation = UUID()
        refreshing = nil
        if !inChats { link = nil }
        inChats = false
        connected = false
        detail = nil
        selected = nil
        lastRefresh = nil
        pressure = nil
        catalog = nil
        problem = nil
        message = nil
        threads = []
        draft = Draft()
        limit = 100
        Task { await previous?.close() }
    }

    private func load(_ id: UUID) -> Draft {
        let key = namespace + id.uuidString
        if let cached = drafts[key] { return cached }
        guard let data = defaults.data(forKey: key) else { return Draft() }
        return (try? JSONDecoder().decode(Draft.self, from: data)) ?? Draft()
    }

    private func persistDraft(_ value: Draft, forKey key: String) {
        if value == Draft() { defaults.removeObject(forKey: key) }
        else { defaults.set(try? JSONEncoder().encode(value), forKey: key) }
    }

    func flushDrafts() {
        draftSaveTask?.cancel()
        draftSaveTask = nil
        guard !pendingDraftWrites.isEmpty else { return }
        let pending = pendingDraftWrites
        pendingDraftWrites.removeAll()
        for (key, value) in pending {
            persistDraft(value, forKey: key)
        }
    }

    private func store(_ value: Draft, for id: UUID, persistNow: Bool = true) {
        let key = namespace + id.uuidString
        drafts[key] = value
        if persistNow {
            pendingDraftWrites.removeValue(forKey: key)
            persistDraft(value, forKey: key)
        } else {
            pendingDraftWrites[key] = value
            draftSaveTask?.cancel()
            draftSaveTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(300))
                guard !Task.isCancelled else { return }
                self?.flushDrafts()
            }
        }
        if selected == id, draft != value { draft = value }
    }

    func edit(_ text: String) {
        guard let id = selected, sending != id, draft.pending == nil else { return }
        store(Draft(text: text), for: id, persistNow: false)
        if message != nil { message = nil }
    }

    func resolve(keep: Bool) {
        guard let id = selected, sending != id, draft.pending != nil else { return }
        store(Draft(text: keep ? draft.text : ""), for: id, persistNow: true)
        if message != nil { message = nil }
    }

    func select(_ id: UUID?) {
        guard active, selected != id, id == nil || threads.contains(where: { $0.id == id }) else { return }
        assignSelection(id)
    }

    private func assignSelection(_ id: UUID?) {
        flushDrafts()
        generation = UUID()
        refreshing = nil
        selected = id
        defaults.set(id?.uuidString, forKey: namespace + "selection")
        limit = 100
        detail = nil
        draft = id.map(load) ?? Draft()
        message = nil
    }

    func more() {
        limit = min(500, limit + 100)
        Task { await refresh(force: true) }
    }

    func refresh(force: Bool = false) async {
        guard active, let link, refreshing == nil || force else { return }
        let ticket = UUID(), visit = generation
        refreshing = ticket
        defer { if refreshing == ticket { refreshing = nil } }
        do {
            let result = try await link.snapshot(selected: selected, knownRevision: force ? nil : detail?.revision, limit: limit)
            guard active, visit == generation, refreshing == ticket, !Task.isCancelled else { return }
            if threads != result.threads { threads = result.threads }
            noteVersion(result.version)
            await updateDirectory(result.threads)
            if catalog != result.catalog { catalog = result.catalog }
            if pressure != result.pressure { pressure = result.pressure }
            if !connected { connected = true }
            lastRefresh = Date()
            if problem != nil { problem = nil }
            if selected == nil {
                select(threads.first?.id)
            } else if current == nil {
                if detail != nil { detail = nil }
                let missing = "This thread is no longer available on " + Flavor.otherComputer + "."
                if problem != missing { problem = missing }
            } else if let value = result.detail, value.id == selected, detail != value {
                detail = value
            }
        } catch {
            guard active, visit == generation, refreshing == ticket, !Task.isCancelled else { return }
            if connected { connected = false }
            let message = (error as? StudioLinkError ?? .disconnected).localizedDescription
            if problem != message { problem = message }
            if directoryError != message { directoryError = message }
        }
    }

    private(set) var creating = false
    var revealCreated: UUID?

    func create(_ request: StudioCreation, operation: UUID) async throws {
        guard !creating else { throw StudioLinkError.unavailable }
        creating = true
        defer { creating = false }
        let connection = link ?? makeLink()
        link = connection
        let row: StudioThread
        do {
            row = try await connection.create(request, operation: operation)
        } catch {
            if !active { link = nil; await connection.close() }
            throw error
        }
        // Change workspaces only after the Studio acknowledges creation.
        if !active {
            link = connection
            active = true
            selected = nil
        }
        threads.removeAll { $0.id == row.id }
        threads.insert(row, at: 0)
        let entry = ThreadListing(computer: Flavor.otherComputer, label: Flavor.otherComputer, chat: row.id,
                                  title: row.title, backend: row.backend, date: row.record.updatedAt,
                                  running: row.running, waiting: row.waiting, category: row.record.chatCategoryID, tags: row.record.tags,
                                  agentID: row.record.assistantID, place: row.place)
        await saveDirectory([entry] + directory.filter { $0.chat != row.id })
        directoryError = nil
        select(row.id)
        connected = true
        problem = nil
        detail = row
        revealCreated = row.id
    }

    func submit() async {
        flushDrafts()
        guard canSend, let id = selected, let link else { return }
        let op = UUID(), original = draft.text
        sending = id
        // Persist before writing. Quitting mid-send must never create a retry.
        store(Draft(text: original, pending: op), for: id)
        message = nil
        do {
            try await link.send(original, to: id, operation: op)
            store(Draft(), for: id)
        } catch {
            let result = error as? StudioLinkError ?? .disconnected
            if case .uncertain = result {
                // Keep the unresolved draft until the user compares it with the thread.
            } else {
                store(Draft(text: original), for: id)
                if selected == id { message = result.localizedDescription }
            }
        }
        sending = nil
        if active, selected == id { await refresh(force: true) }
    }
}
#endif
