import Foundation

/// Shared identities stay stable when a UI is replaced or a daemon is restarted.
enum RuntimePaths {
    static var data: URL {
        if let path = ProcessInfo.processInfo.environment["CHATTERBOX_DATA_DIR"], !path.isEmpty {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return Flavor.current.dataDirectory
    }
    static var isIsolatedDataDir: Bool {
        data.resolvingSymlinksInPath().standardizedFileURL.path
            != Flavor.current.dataDirectory.resolvingSymlinksInPath().standardizedFileURL.path
    }
    static var capabilitiesDirectory: URL {
        data.appendingPathComponent("Capabilities", isDirectory: true)
    }
    static var tagsDirectory: URL {
        isIsolatedDataDir ? data.appendingPathComponent("Tags", isDirectory: true) : Flavor.current.tagsDirectory
    }
    static var hubsDirectory: URL {
        isIsolatedDataDir ? data.appendingPathComponent("Hubs", isDirectory: true) : Flavor.current.hubsDirectory
    }
    static var skillsDirectory: URL {
        isIsolatedDataDir ? data.appendingPathComponent("Skills", isDirectory: true) : Flavor.current.skillsDirectory
    }
    static var sidechatsDirectory: URL {
        isIsolatedDataDir ? data.appendingPathComponent("Sidechats", isDirectory: true) : Flavor.current.sidechatsDirectory
    }
    static var chatsDirectory: URL {
        isIsolatedDataDir ? data.appendingPathComponent("Chats", isDirectory: true) : Flavor.current.chatsDirectory
    }
    private final class NormalizeCache: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String: String] = [:]
        private let maxEntries = 4096

        func normalize(_ folder: String) -> String {
            lock.lock()
            if let hit = entries[folder] {
                lock.unlock()
                return hit
            }
            lock.unlock()
            let resolved = URL(fileURLWithPath: folder).standardizedFileURL.resolvingSymlinksInPath().path
            lock.lock()
            if entries.count >= maxEntries { entries.removeAll(keepingCapacity: true) }
            entries[folder] = resolved
            if resolved != folder { entries[resolved] = resolved }
            lock.unlock()
            return resolved
        }

        func clear() {
            lock.lock()
            entries.removeAll(keepingCapacity: false)
            lock.unlock()
        }
    }
    private static let normalizeCache = NormalizeCache()

    static func normalize(_ folder: String) -> String { normalizeCache.normalize(folder) }
    static func clearNormalizeCache() { normalizeCache.clear() }
    static func effortLabel(_ effort: String) -> String { EffortNames.label(effort) }
}

/// Runtime emits domain activity; each process supplies its own side effects.
/// The conversation core never starts a UI or a scheduler.
@MainActor enum RuntimeHooks {
    /// Called when an Agent's automation run finishes; returns true if messages were delegated.
    static var agentRunEnded: (UUID, UUID, String?) -> Bool = { _, _, _ in true }
    /// Validates an Agent's `tell` delegation against its scope and returns its persistent
    /// Agent name & chat ID (so replies reach the live Agent rather than an archived run).
    static var agentTell: (UUID, ChatSession) throws -> (name: String, sessionID: UUID)? = { _, _ in nil }
    /// Applies a Chatterbox-owned Agent scope-change approval after Shelby taps Allow, returning a
    /// concise confirmation line for the transcript.
    static var applyScopeApproval: (JSON) throws -> String = { _ in
        throw RuntimeFailure("Scope approvals run in Chatterbox's background service.")
    }
    /// A thread waiting to become its Space's main one (`mainPending`) got its first message.
    static var firstMessage: (ChatSession) -> Void = { $0.record.mainPending = nil }
    static var note: (String) -> Void = { _ in }
    /// A few sentences in the Mac's voice, as a sound file, for a reply read on the phone.
    static var speech: (String) async throws -> Data = { _ in throw RuntimeFailure("This Mac has no voice.") }
    /// What an Agent should know with its next message: news of its that didn't arrive.
    static var agentNews: (UUID) -> String? = { _ in nil }
    static var clearSuggestions: (ChatSession) -> Void = { _ in }
    /// A turn that began then has ended: the pages it made are kept for Reports (ReportLibrary).
    static var turnMade: (ChatSession, Date?) -> Void = { _, _ in }
    static var turnEnded: (ChatSession) -> Void = { $0.automaticTurn = false }
}
