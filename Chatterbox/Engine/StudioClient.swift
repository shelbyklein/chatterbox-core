#if os(macOS) && !CHATTERBOX_HEADLESS
import Foundation
import Observation

/// Separate from AppModel, its local sessions and the local outbox. Nothing
/// entered here is routed by the current selection on the MacBook.
@Observable @MainActor
final class StudioClient {
    static let shared = StudioClient()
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

    init(defaults: UserDefaults = .standard, makeLink: @escaping () -> any StudioTransport = { StudioLink() }) {
        self.defaults = defaults
        self.makeLink = makeLink
    }
    private var namespace: String { "\(Flavor.current.appBundleID).studio.\(Flavor.studioDestination)." }
    var current: StudioThread? { threads.first { $0.id == selected } }
    var status: String { connected ? "Connected" : problem == nil ? "Connecting…" : "Offline" }
    var canSend: Bool {
        let text = draft.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return active && connected && current?.available == true && detail?.id == selected &&
            sending == nil && draft.pending == nil && !text.isEmpty && !text.hasPrefix("!") && text.utf8.count <= 16000
    }

    func enter() {
        guard !active else { return }
        link = makeLink()
        generation = UUID()
        problem = nil
        selected = defaults.string(forKey: namespace + "selection").flatMap(UUID.init(uuidString:))
        draft = selected.map(load) ?? Draft()
        active = true
    }

    func leave() {
        let previous = link
        active = false
        generation = UUID()
        refreshing = nil
        link = nil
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

    private func store(_ value: Draft, for id: UUID) {
        let key = namespace + id.uuidString
        drafts[key] = value
        if value == Draft() { defaults.removeObject(forKey: key) }
        else { defaults.set(try? JSONEncoder().encode(value), forKey: key) }
        if selected == id { draft = value }
    }

    func edit(_ text: String) {
        guard let id = selected, sending != id, draft.pending == nil else { return }
        store(Draft(text: text), for: id)
        message = nil
    }

    func resolve(keep: Bool) {
        guard let id = selected, sending != id, draft.pending != nil else { return }
        store(Draft(text: keep ? draft.text : ""), for: id)
        message = nil
    }

    func select(_ id: UUID?) {
        guard active, selected != id, id == nil || threads.contains(where: { $0.id == id }) else { return }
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
            catalog = result.catalog
            pressure = result.pressure
            connected = true
            lastRefresh = Date()
            problem = nil
            if selected == nil || current == nil {
                select(threads.first?.id)
            } else if let value = result.detail, value.id == selected {
                detail = value
            }
        } catch {
            guard active, visit == generation, refreshing == ticket, !Task.isCancelled else { return }
            connected = false
            problem = (error as? StudioLinkError ?? .disconnected).localizedDescription
        }
    }

    private(set) var creating = false
    var revealCreated: UUID?

    func create(_ request: StudioCreation, operation: UUID) async throws {
        guard !creating else { throw StudioLinkError.unavailable }
        creating = true
        defer { creating = false }
        let connection = link ?? makeLink()
        let row: StudioThread
        do {
            row = try await connection.create(request, operation: operation)
        } catch {
            if !active { await connection.close() }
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
        select(row.id)
        connected = true
        problem = nil
        detail = row
        revealCreated = row.id
    }

    func submit() async {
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
