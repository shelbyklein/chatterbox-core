import Foundation

/// A validated destination Space for a delegated work thread.
struct WorkDestination {
    let hub: Hub
    let folder: String
    let name: String
}

/// Manages work threads (`work start` / `work list` / `work report` / `work done`):
/// fresh Chatterbox threads that do one piece of work for a front thread and report back to it.
@MainActor
final class WorkThreadStore {
    static let shared = WorkThreadStore()
    typealias Failure = CompanionServer.Failure

    /// How long a completed (archived) work thread still appears in `work list` / Work strip.
    static let doneWindow: TimeInterval = 7 * 86_400

    /// Sends a new work thread's brief as its first message. Tests replace this so no agent starts.
    var sendFirstMessage: (ChatSession, String) -> Void = { session, text in session.send(text) }

    private var model: AppModel? { CompanionServer.shared.model }

    private static func clean(_ text: String?) -> String? {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }

    static func title(_ text: String) -> String {
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
        let flat = line.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return flat.count > 90 ? String(flat.prefix(89)).trimmingCharacters(in: .whitespaces) + "\u{2026}" : flat
    }

    private static func workSpaceNames() -> [String: String] {
        guard let data = try? Data(contentsOf: RuntimePaths.data.appendingPathComponent("SpaceNames.json")) else { return [:] }
        return (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
    }

    /// Resolve only catalog entries belonging to this caller. Never treat an
    /// arbitrary path or a partial title match as permission to change folders.
    func resolveWorkPlace(_ requested: String, from front: ChatSession) throws -> WorkDestination {
        guard let model, let name = Self.clean(requested) else {
            throw Failure(status: 400, message: "Name the destination Space.")
        }
        var hubs = [Hub]()
        if let id = front.record.agentID {
            guard let agent = AgentStore.shared.agent(id: id) else { throw Failure(status: 403, message: "Unknown agent.") }
            hubs = agent.effectiveScopes.compactMap { AgentStore.shared.hubForScope($0) }
        } else if let id = front.record.hubID, let hub = model.activeHubs.first(where: { $0.id == id }) {
            hubs = [hub]
        }
        let names = Self.workSpaceNames()
        var hits = [String: WorkDestination]()
        for hub in hubs {
            let root = RuntimePaths.normalize(hub.folder)
            var candidates = [String: String]()
            for space in hub.spokes where space.kind == .project {
                let path = space.normalizedTarget
                candidates[path] = space.label ?? (path as NSString).lastPathComponent
            }
            for (key, label) in names where key.hasPrefix("project:" + root + "/") {
                candidates[String(key.dropFirst(8))] = label
            }
            for (path, label) in candidates {
                let display = names["project:" + path] ?? label
                guard [display, label, (path as NSString).lastPathComponent].contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) else { continue }
                let url = URL(fileURLWithPath: path)
                var isDir: ObjCBool = false
                guard path == url.standardizedFileURL.path,
                      url.resolvingSymlinksInPath().path == path,
                      FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else { continue }
                hits[path] = WorkDestination(hub: hub, folder: path, name: display)
            }
        }
        guard hits.count == 1, let result = hits.values.first else {
            throw Failure(status: 400, message: hits.isEmpty ? "No available Space named \u{201C}\(name)\u{201D} in this Hub." : "Several Spaces match \u{201C}\(name)\u{201D}. Use a unique folder name.")
        }
        return result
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
        if let modelName = Self.clean(body.model) { CompanionMapper.apply(.init(model: modelName), to: session) }
        // Started once the Mac isn't under pressure (ChatSession+Pressure).
        session.sendFirstOrHold(brief) { sendFirstMessage(session, $0) }
        front.noteWorkStarted(session)
        return session
    }

    private func newWorkThread(of front: ChatSession, title: String, destination: WorkDestination? = nil) throws -> ChatSession {
        guard let model else { throw Failure(status: 503, message: "Chatterbox is starting.") }
        let shown = model.selectedID
        defer { if let shown, model.sessions.contains(where: { $0.id == shown }) { model.selectedID = shown } }
        do {
            return try model.newWorkThread(of: front, title: title, destination: destination)
        } catch {
            throw Failure(status: 503, message: "Could not save the new work thread.")
        }
    }

    /// Archives a finished work thread cleanly (used by `work done`).
    func complete(_ chatID: UUID) throws {
        guard let model, let session = model.sessions.first(where: { $0.id == chatID }) else {
            throw Failure(status: 404, message: "That session is gone.")
        }
        guard !session.isRunning else {
            throw Failure(status: 409, message: "That session is working. Mark it complete once it finishes.")
        }
        if session.record.archivedAt == nil {
            let shown = model.selectedID
            model.archive(session)
            if let shown, shown != session.id, model.sessions.contains(where: { $0.id == shown }) { model.selectedID = shown }
        }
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
            let place = names["project:" + folder]
                ?? session.record.hubID.flatMap { model.hub($0) }?.spokes.first(where: { $0.normalizedTarget == folder })?.label
                ?? (folder as NSString).lastPathComponent
            return .init(
                place: place,
                id: session.id,
                title: session.title,
                state: state,
                backend: session.record.backend.rawValue,
                updatedAt: session.record.updatedAt,
                status: state == "working" ? session.lastActionSummary.map { TextClip.short($0, limit: 160) } : nil
            )
        }
    }

    /// The service socket's "work" operation: `action` start or list.
    /// Report and done are handled in RuntimeServer.
    func workOperation(_ body: JSON, in session: ChatSession, agent: Bool) throws -> JSON {
        guard let model else { throw Failure(status: 503, message: "Chatterbox is starting.") }
        switch body["action"]?.string ?? "list" {
        case "list":
            let front = session.record.workOf.flatMap { id in model.sessions.first { $0.id == id } } ?? session
            return try .value(workThreads(of: front))
        case "start":
            guard let request = try? body.decode(Companion.WorkStartRequest.self) else {
                throw Failure(status: 400, message: "Name the work thread and give it a brief.")
            }
            let work = try startWork(from: session, request, source: agent ? session.record.backend.rawValue : "you")
            return try .value(CompanionMapper.detail(work, model: model))
        default:
            throw RuntimeFailure("unsupported_operation")
        }
    }
}
