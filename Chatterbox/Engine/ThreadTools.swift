import Foundation
import Observation

/// The tools a thread gets, as chips: its sidebar's Tools section on the Mac, and the phone's
/// About panel (ChatDetail.tools). Reading the agents' own configs can take a moment (a large
/// ~/.claude.json), so it's done off the main thread and kept for a minute per agent and folder.
@MainActor @Observable
final class ThreadTools {
    static let shared = ThreadTools()
    private var entries: [String: [Companion.ToolChip]] = [:]
    /// Keeps the last resolved chips per session so Tools never flashes empty while a fresh
    /// lookup runs after a tool or scope change.
    private var lastBySession: [UUID: [Companion.ToolChip]] = [:]
    @ObservationIgnored private var checkedAt: [String: Date] = [:]
    @ObservationIgnored private var loading: Set<String> = []
    static let lifetime: TimeInterval = 60

    /// What the session gets, newest known; nil until the first look finishes. Asking starts a
    /// fresh look when the last one is over a minute old.
    func chips(for session: ChatSession) -> [Companion.ToolChip]? {
        let key = Self.key(session)
        let cached = entries[key]
        if checkedAt[key].map({ Date().timeIntervalSince($0) > Self.lifetime }) ?? true { refresh(session, key: key) }
        return cached ?? lastBySession[session.id]
    }

    #if DEBUG
    /// For render tests: these chips, as if just looked up, so no real agent config is read.
    func seed(_ chips: [Companion.ToolChip], for session: ChatSession) {
        let key = Self.key(session)
        entries[key] = chips
        lastBySession[session.id] = chips
        checkedAt[key] = .distantFuture
    }
    #endif

    private static func key(_ session: ChatSession) -> String {
        "\(session.record.backend.rawValue)|\(session.record.boundFolder ?? "")|\(session.record.hubID?.uuidString ?? "")|\(session.record.studioID?.uuidString ?? "")|\(session.record.agentID?.uuidString ?? "")|\(ToolScopes.fingerprint(for: session))"
    }

    private func refresh(_ session: ChatSession, key: String) {
        guard loading.insert(key).inserted else { return }
        let sessionID = session.id
        let backend = session.record.backend, folder = session.record.boundFolder
        let tools = ToolScopes.effective(for: session)
        Task {
            let chips = await Task.detached(priority: .utility) {
                Self.chips(ToolDiscovery.loadedServers(backend, projectFolder: folder, tools: tools), off: tools.off)
            }.value
            self.loading.remove(key)
            self.checkedAt[key] = Date()
            if self.entries[key] != chips {
                self.entries[key] = chips
            }
            if self.lastBySession[sessionID] != chips {
                self.lastBySession[sessionID] = chips
            }
        }
    }

    /// Active servers the agent loads for this thread (disabled servers and connectors are omitted;
    /// use Manage Tools… to inspect or re-enable anything switched off).
    nonisolated static func chips(_ servers: [ToolDiscovery.LoadedServer], off: Set<String>) -> [Companion.ToolChip] {
        var seen = Set<String>()
        var chips: [Companion.ToolChip] = []
        for server in servers where seen.insert(server.name).inserted {
            let on = server.state == .on || server.state == .addedInChatterbox
            guard on else { continue }
            chips.append(.init(name: server.name, kind: "server", isOn: true))
        }
        return chips
    }
}
