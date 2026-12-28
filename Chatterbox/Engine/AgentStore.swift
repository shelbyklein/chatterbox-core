import Foundation
import CryptoKit
import ImageIO
import UniformTypeIdentifiers

// MARK: - Agent Memory

/// An Agent's durable memory files (`instructions.md`, `projects.md`, `index.md`, `reported.md`,
/// `notes/`, `progress/`, and `avatar.png`). Hub-scoped Agents keep their memory inside
/// `<hub>/agent/`; non-Hub Agents keep theirs under `Agents/<id>/`.
struct AgentMemory {
    var directory: URL
    /// The newest lines of `reported.md` a run sees.
    static let reportedLines = 60
    /// Max characters of `projects.md` injected into a run prompt so memory stays bounded.
    static let projectsPromptLimit = 12_000

    /// Resolves a Hub-scoped Agent's Hub root folder so its memory lives right at `<hub>/agent/`.
    /// Wired by `AgentStore` (daemon) and `AgentModel` (Mac app).
    nonisolated(unsafe) static var hubFolderResolver: (UUID) -> String? = { _ in nil }

    /// An Agent's own isolated memory directory:
    /// - `<hub>/agent/` when the Agent is scoped to a Hub (when using the default data root)
    /// - otherwise `Agents/<id>/` (migrating/falling back from legacy `Desk/Agents/<id>/` or `Desk/Assistants/<id>/`).
    static func forAgent(_ id: UUID, root: URL = RuntimePaths.data) -> AgentMemory {
        if root.standardizedFileURL == RuntimePaths.data.standardizedFileURL,
           let hubFolder = hubFolderResolver(id),
           !hubFolder.isEmpty {
            return AgentMemory(directory: URL(fileURLWithPath: hubFolder).appendingPathComponent("agent", isDirectory: true))
        }
        return standardOrLegacyDirectory(for: id, root: root)
    }

    /// Standard non-Hub memory directory (`Agents/<id>/`), falling back to legacy Desk paths if present.
    static func standardOrLegacyDirectory(for id: UUID, root: URL = RuntimePaths.data) -> AgentMemory {
        let fm = FileManager.default
        let standardDir = root.appendingPathComponent("Agents/\(id.uuidString)", isDirectory: true)
        if fm.fileExists(atPath: standardDir.path) {
            return AgentMemory(directory: standardDir)
        }
        let legacyAgentsDir = root.appendingPathComponent("Desk/Agents/\(id.uuidString)", isDirectory: true)
        if fm.fileExists(atPath: legacyAgentsDir.path) {
            return AgentMemory(directory: legacyAgentsDir)
        }
        let legacyAssistantsDir = root.appendingPathComponent("Desk/Assistants/\(id.uuidString)", isDirectory: true)
        if fm.fileExists(atPath: legacyAssistantsDir.path) {
            return AgentMemory(directory: legacyAssistantsDir)
        }
        return AgentMemory(directory: standardDir)
    }

    /// Copies any existing files from an Agent's legacy `Desk/Agents/<id>` or `Desk/Assistants/<id>`
    /// folder into its current destination (`<hubFolder>/agent/` or `Agents/<id>/`) without overwriting.
    static func migrateToHubIfNeeded(agentID: UUID, hubFolder: String, root: URL = RuntimePaths.data) {
        let dest = URL(fileURLWithPath: hubFolder).appendingPathComponent("agent", isDirectory: true)
        migrateLegacy(agentID: agentID, to: dest, root: root)
    }

    static func migrateToStandardIfNeeded(agentID: UUID, root: URL = RuntimePaths.data) {
        let dest = root.appendingPathComponent("Agents/\(agentID.uuidString)", isDirectory: true)
        migrateLegacy(agentID: agentID, to: dest, root: root)
    }

    private static func migrateLegacy(agentID: UUID, to dest: URL, root: URL) {
        let fm = FileManager.default
        let sources = [
            root.appendingPathComponent("Desk/Agents/\(agentID.uuidString)", isDirectory: true),
            root.appendingPathComponent("Desk/Assistants/\(agentID.uuidString)", isDirectory: true),
        ]
        for legacy in sources {
            guard legacy.standardizedFileURL != dest.standardizedFileURL,
                  fm.fileExists(atPath: legacy.path),
                  let entries = try? fm.contentsOfDirectory(atPath: legacy.path) else { continue }
            try? fm.createDirectory(at: dest, withIntermediateDirectories: true)
            for name in entries where !name.hasPrefix(".") {
                let src = legacy.appendingPathComponent(name)
                let dst = dest.appendingPathComponent(name)
                if !fm.fileExists(atPath: dst.path) {
                    try? fm.copyItem(at: src, to: dst)
                }
            }
        }
    }

    /// The Agent's profile picture file, beside its memory files (`avatar.png`).
    var avatarURL: URL { directory.appendingPathComponent("avatar.png") }

    var avatarUpdatedAt: Date? {
        guard let values = try? avatarURL.resourceValues(forKeys: [.contentModificationDateKey]),
              let date = values.contentModificationDate else { return nil }
        return Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded())
    }

    func readAvatar() -> Data? {
        try? Data(contentsOf: avatarURL)
    }

    func writeAvatar(_ data: Data) throws {
        guard !data.isEmpty, data.count <= 8 * 1024 * 1024 else {
            throw NSError(domain: "AgentMemory", code: 400, userInfo: [NSLocalizedDescriptionKey: "Avatar image must be under 8 MB."])
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let previous = avatarUpdatedAt
        try data.write(to: avatarURL, options: .atomic)
        if let previous, let current = avatarUpdatedAt, current <= previous {
            try FileManager.default.setAttributes([.modificationDate: previous.addingTimeInterval(1)], ofItemAtPath: avatarURL.path)
        }
    }

    func deleteAvatar() {
        try? FileManager.default.removeItem(at: avatarURL)
    }

    func ensure(agentName: String? = nil, scopeLabel: String? = nil, initialInstructions: String? = nil) {
        let fm = FileManager.default
        for folder in ["notes", "progress"] { try? fm.createDirectory(at: directory.appendingPathComponent(folder), withIntermediateDirectories: true) }
        let scope = scopeLabel ?? "General"
        let defaultInstructions: String
        if let custom = initialInstructions?.trimmingCharacters(in: .whitespacesAndNewlines), !custom.isEmpty {
            defaultInstructions = custom + "\n"
        } else if let name = agentName {
            defaultInstructions = """
                # \(name) (\(scope))

                - Manage work within the **\(scope)** scope only.
                - Keep `projects.md` up to date on every run with current and past projects (status, linked Chatterbox thread ID/title, source references, stakeholders, and durable context).
                - When pulling new data (email replies, ClickUp comments/status changes, assets, feedback, or resolved blockers) that belongs to a project with an active Chatterbox thread, delegate a concise update directly to that thread with `tell "<CHAT_ID>" "..."` (never `tell` archived threads, and never repeat an update you already delegated).
                - Read-only on external tools: never send emails, post ClickUp/GitHub comments, or perform outbound actions without Shelby's explicit approval.
                - Stay quiet when nothing changed.
                """
        } else {
            defaultInstructions = "# Agent Instructions\n\nRead-only on external tools; prepare work, never act outbound without Shelby's approval. Stay quiet when nothing changed.\n"
        }
        let defaultProjects = """
            # Projects (\(scope))

            Keep this file updated on every run with every current and past project in this scope: project name, status, linked Chatterbox thread ID & title, external source references (ClickUp, email, GitHub), stakeholders, and durable context.

            ## Current Projects

            ## Past Projects
            """
        let seeds = [
            "instructions.md": defaultInstructions,
            "projects.md": defaultProjects + "\n",
            "index.md": "# Index\n\nOne line per note or progress file: path — what it holds.\n",
            "reported.md": "# Already told Shelby\n\n",
        ]
        for (name, text) in seeds where !fm.fileExists(atPath: directory.appendingPathComponent(name).path) {
            try? text.write(to: directory.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
    }

    func writeInstructions(_ text: String) {
        ensure()
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        try? (cleaned.isEmpty ? "" : cleaned + "\n").write(to: directory.appendingPathComponent("instructions.md"), atomically: true, encoding: .utf8)
    }

    func read(_ name: String) -> String { (try? String(contentsOf: directory.appendingPathComponent(name), encoding: .utf8)) ?? "" }

    func listFiles(agentName: String? = nil, scopeLabel: String? = nil) -> [Companion.AgentMemoryFile] {
        ensure(agentName: agentName, scopeLabel: scopeLabel)
        let fm = FileManager.default
        let root = directory.standardizedFileURL
        let rootPrefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        let coreOrder = ["projects.md", "instructions.md", "index.md", "reported.md"]
        var found: [String: URL] = [:]

        if let enumerator = fm.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) {
            for case let url as URL in enumerator {
                let std = url.standardizedFileURL
                guard std.path.hasPrefix(rootPrefix) else { continue }
                let values = try? std.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                guard values?.isRegularFile == true else { continue }
                if let size = values?.fileSize, size > 512_000 { continue }
                let rel = String(std.path.dropFirst(rootPrefix.count))
                found[rel] = std
            }
        }

        let extras = found.keys.filter { !coreOrder.contains($0) }.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        let orderedPaths = coreOrder.filter { found[$0] != nil } + extras
        return orderedPaths.compactMap { rel in
            guard let url = found[rel], let content = try? String(contentsOf: url, encoding: .utf8) else { return nil }
            let updatedAt = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            return Companion.AgentMemoryFile(path: rel, content: content, updatedAt: updatedAt)
        }
    }

    func writeFile(relativePath: String, content: String, agentName: String? = nil, scopeLabel: String? = nil) throws {
        ensure(agentName: agentName, scopeLabel: scopeLabel)
        let trimmed = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("/"), !trimmed.contains("\\") else {
            throw NSError(domain: "AgentMemory", code: 400, userInfo: [NSLocalizedDescriptionKey: "Invalid memory file path."])
        }
        let segments = trimmed.split(separator: "/").map(String.init)
        guard !segments.isEmpty, segments.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.hasPrefix(".") }) else {
            throw NSError(domain: "AgentMemory", code: 400, userInfo: [NSLocalizedDescriptionKey: "Invalid memory file path."])
        }
        let root = directory.standardizedFileURL
        let rootPrefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        let target = root.appendingPathComponent(segments.joined(separator: "/")).standardizedFileURL
        guard target.path.hasPrefix(rootPrefix) else {
            throw NSError(domain: "AgentMemory", code: 400, userInfo: [NSLocalizedDescriptionKey: "Path escapes Agent memory directory."])
        }
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try content.write(to: target, atomically: true, encoding: .utf8)
    }

    func appendReported(_ line: String, at date: Date = Date()) {
        ensure()
        let stamp = date.formatted(.iso8601.year().month().day().dateSeparator(.dash).time(includingFractionalSeconds: false))
        let file = directory.appendingPathComponent("reported.md")
        let text = read("reported.md") + "- \(stamp) \(line.replacingOccurrences(of: "\n", with: " "))\n"
        try? text.write(to: file, atomically: true, encoding: .utf8)
    }

    func promptText() -> String {
        ensure()
        let projectsRaw = read("projects.md").trimmingCharacters(in: .whitespacesAndNewlines)
        let projects = projectsRaw.count > Self.projectsPromptLimit
            ? String(projectsRaw.prefix(Self.projectsPromptLimit)) + "\n\u{2026} (truncated; read \(directory.appendingPathComponent("projects.md").path) for full history)"
            : projectsRaw
        let reported = read("reported.md").split(separator: "\n", omittingEmptySubsequences: false).suffix(Self.reportedLines).joined(separator: "\n")
        return """
            --- instructions.md ---
            \(read("instructions.md").trimmingCharacters(in: .whitespacesAndNewlines))
            --- projects.md ---
            \(projects)
            --- index.md ---
            \(read("index.md").trimmingCharacters(in: .whitespacesAndNewlines))
            --- reported.md (newest) ---
            \(reported.trimmingCharacters(in: .whitespacesAndNewlines))
            """
    }
}

// MARK: - Standalone AgentStore

/// Owns Hub Agents (`agents.json` + `Agents/`), their memory, avatars, scope rules,
/// background watchers, and run lifecycle. Automatically migrates legacy `agents` from
/// `desk.json` on first boot if `agents.json` does not yet exist.
@MainActor
final class AgentStore {
    static let shared = AgentStore()
    typealias Failure = CompanionServer.Failure

    private(set) var agents: [Companion.Agent] = []
    private(set) var revision = 1
    var onChange: ((Companion.AgentsSnapshot) -> Void)?

    /// Tracks how many messages an Agent delegated to project threads via `tell` during its active run.
    private var agentRunDelegations: [UUID: Int] = [:]
    /// One undo per Agent for self-service avatar edits.
    private var avatarUndo: [UUID: (before: Data?, applied: SHA256.Digest)] = [:]

    private let file: URL
    private var shown: [Companion.Agent]?
    private var refreshScheduled = false
    private var saveScheduled = false
    private var model: AppModel? { CompanionServer.shared.model }

    private struct Saved: Codable {
        var revision: Int
        var agents: [Companion.Agent]
    }

    private struct LegacyDeskFile: Decodable {
        var revision: Int?
        var agents: [Companion.Agent]?
        var assistants: [Companion.Agent]?
    }

    /// Compact summary of a Chatterbox session in an Agent's scope (active or recently archived).
    struct ScopeThread: Codable, Equatable {
        var id: UUID
        var title: String
        var place: String?
        var archived: Bool
        var running: Bool
        var waitingOnYou: Bool
        var updatedAt: Date
    }

    init(file: URL = RuntimePaths.data.appendingPathComponent("agents.json")) {
        self.file = file
        AgentMemory.hubFolderResolver = { [weak self] agentID in
            self?.hubFolder(forAgent: agentID)
        }
        let fm = FileManager.default
        if let data = try? Data(contentsOf: file) {
            if let saved = try? Companion.decoder.decode(Saved.self, from: data) {
                agents = saved.agents
                revision = saved.revision + 1
            } else {
                let aside = file.deletingPathExtension().appendingPathExtension("unreadable.json")
                try? fm.removeItem(at: aside)
                try? fm.moveItem(at: file, to: aside)
                RuntimeHooks.note("Saved agents couldn't be read; kept as \(aside.lastPathComponent).")
            }
        } else {
            // One-time migration from legacy desk.json + Desk/ watcher checkpoints & agent folders.
            let dataDir = file.deletingLastPathComponent()
            let legacyDesk = dataDir.appendingPathComponent("desk.json")
            if let data = try? Data(contentsOf: legacyDesk),
               let legacy = try? Companion.decoder.decode(LegacyDeskFile.self, from: data) {
                let migrated = legacy.agents ?? legacy.assistants ?? []
                agents = migrated
                revision = (legacy.revision ?? 1) + 1
                migrateLegacyDeskAssets(in: dataDir)
                save()
            }
        }

        // Ensure per-agent memory folders and Outlook sweep upgrades are up to date.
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
        let dataRoot = file.deletingLastPathComponent()
        for agent in agents {
            if let hubDir = hubFolder(forAgent: agent.id) {
                AgentMemory.migrateToHubIfNeeded(agentID: agent.id, hubFolder: hubDir, root: dataRoot)
            } else {
                AgentMemory.migrateToStandardIfNeeded(agentID: agent.id, root: dataRoot)
            }
            AgentMemory.forAgent(agent.id, root: dataRoot).ensure(agentName: agent.name, scopeLabel: agent.scopeLabel)
        }
    }

    private func migrateLegacyDeskAssets(in dataDir: URL) {
        let fm = FileManager.default
        let agentsDir = dataDir.appendingPathComponent("Agents", isDirectory: true)
        try? fm.createDirectory(at: agentsDir, withIntermediateDirectories: true)

        let legacyCheckpoints = dataDir.appendingPathComponent("Desk/agent-watcher-checkpoints.json")
        let newCheckpoints = agentsDir.appendingPathComponent("watcher-checkpoints.json")
        if fm.fileExists(atPath: legacyCheckpoints.path), !fm.fileExists(atPath: newCheckpoints.path) {
            try? fm.copyItem(at: legacyCheckpoints, to: newCheckpoints)
        }

        let legacyHandoff = dataDir.appendingPathComponent("Desk/outlook-host.json")
        let newHandoff = agentsDir.appendingPathComponent("outlook-host.json")
        if fm.fileExists(atPath: legacyHandoff.path), !fm.fileExists(atPath: newHandoff.path) {
            try? fm.copyItem(at: legacyHandoff, to: newHandoff)
        }
    }

    // MARK: - Snapshots & Persistence

    func snapshot() -> Companion.AgentsSnapshot {
        let live = currentLiveAgents()
        if let shown, shown != live {
            revision += 1
            self.shown = live
            let snap = Companion.AgentsSnapshot(revision: revision, agents: live)
            scheduleSave()
            onChange?(snap)
            return snap
        }
        shown = live
        return Companion.AgentsSnapshot(revision: revision, agents: live)
    }

    func sessionsChanged() {
        guard !refreshScheduled else { return }
        refreshScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.refreshScheduled = false
                _ = self.snapshot()
            }
        }
    }

    func watchersChanged() {
        changed()
    }

    private func changed() {
        revision += 1
        let live = currentLiveAgents()
        shown = live
        save()
        onChange?(Companion.AgentsSnapshot(revision: revision, agents: live))
    }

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
            RuntimeHooks.note("Could not save agents: \(error.localizedDescription)")
        }
    }

    private func persist() throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let savedAgents = agents.map { a -> Companion.Agent in
            var copy = a
            copy.isRunning = nil
            copy.automationCount = nil
            copy.instructions = nil
            copy.avatarUpdatedAt = nil
            copy.quickSkillName = nil
            if var ws = copy.watchers {
                for i in ws.indices {
                    ws[i].lastCheckedAt = nil
                    ws[i].lastTriggeredAt = nil
                    ws[i].lastProblem = nil
                }
                copy.watchers = ws
            }
            return copy
        }
        try Companion.encoder.encode(Saved(revision: revision, agents: savedAgents)).write(to: file, options: .atomic)
    }

    // MARK: - Queries

    func agent(id: UUID) -> Companion.Agent? {
        agents.first { $0.id == id }
    }

    func agent(forSession sessionID: UUID) -> Companion.Agent? {
        agents.first { $0.sessionID == sessionID }
    }

    private func currentLiveAgents() -> [Companion.Agent] {
        let byID = Dictionary((model?.sessions ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let routines = ProjectAutomations.routines(in: ProjectAutomations.load())
        let watcherPoints = AgentWatcherCheckpoints.load()
        let dataRoot = file.deletingLastPathComponent()
        return agents.map { item in
            var copy = item
            let owned = routines.filter { $0.first?.agentID == item.id }
            copy.automationCount = owned.count
            let sessionRunning = byID[item.sessionID]?.isRunning ?? false
            let runRunning = byID.values.contains {
                $0.record.archivedAt == nil && $0.record.agentID == item.id && $0.record.automationID != nil
                    && ($0.isRunning || $0.record.pressureHold != nil)
            }
            copy.isRunning = sessionRunning || runRunning
            let memory = AgentMemory.forAgent(item.id, root: dataRoot)
            let text = memory.read("instructions.md").trimmingCharacters(in: .whitespacesAndNewlines)
            copy.instructions = text.isEmpty ? nil : text
            copy.avatarUpdatedAt = memory.avatarUpdatedAt
            if let qid = item.quickSkillID, !qid.isEmpty {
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

    /// A session's Studio, Hub, or project name (following parent for Sidechats, sidequests, or work threads).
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

    // MARK: - Watchers & Mail Handoff

    private static func sanitizeWatchers(_ raw: [Companion.AgentWatcher]?) -> [Companion.AgentWatcher]? {
        guard let raw else { return nil }
        let cleaned = raw.map { item -> Companion.AgentWatcher in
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

    struct MailHandoff: Codable {
        let agentID: UUID
        let watcherID: UUID
        let studio: Bool
        let watcher: Companion.AgentWatcher?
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

    /// When Mac Studio is the single Agents host (`studioOwnsAgents == true`), Studio runs every
    /// enabled agent and watcher automatically while MacBook stays idle (no duplicate runs).
    func automaticWatcherAgents(studio: Bool, assignment: MailHandoff?, studioOwnsAgents: Bool = false) -> [Companion.Agent] {
        if studioOwnsAgents {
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
        let folder = file.deletingLastPathComponent().appendingPathComponent("Agents")
        let pending = folder.appendingPathComponent("outlook-handoff.json")
        let receipt = folder.appendingPathComponent("outlook-host.json")
        let fm = FileManager.default
        if fm.fileExists(atPath: pending.path) {
            let data = try Data(contentsOf: pending)
            let request = try Companion.decoder.decode(MailHandoff.self, from: data)
            try applyMailHandoff(request, studio: studio)
            let done = MailHandoff(agentID: request.agentID, watcherID: request.watcherID, studio: studio, watcher: nil)
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            try Companion.encoder.encode(done).write(to: receipt, options: .atomic)
            try fm.removeItem(at: pending)
        }
        guard fm.fileExists(atPath: receipt.path) else { return nil }
        return try Companion.decoder.decode(MailHandoff.self, from: Data(contentsOf: receipt))
    }

    func checkAgentWatchers(_ id: UUID, watcherID: UUID? = nil) throws {
        guard let item = agents.first(where: { $0.id == id }) else {
            throw Failure(status: 404, message: "That Agent is gone.")
        }
        guard !(item.watchers ?? []).isEmpty else {
            throw Failure(status: 400, message: "\(item.name) has no watchers configured yet.")
        }
        #if CHATTERBOX_HEADLESS
        AgentWatcherEngine.shared.checkNow(agentID: id, watcherID: watcherID)
        #else
        _ = watcherID
        throw Failure(status: 503, message: "Agent watchers run in Chatterbox's background service.")
        #endif
    }

    // MARK: - Scopes & Sessions

    /// Resolves a `"hub"` AgentScope to its live Hub record.
    func hubForScope(_ scope: Companion.AgentScope) -> Hub? {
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

    private func sanitizeScopes(_ raw: [Companion.AgentScope]) -> [Companion.AgentScope] {
        var out: [Companion.AgentScope] = []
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
            let normalized = Companion.AgentScope(kind: kind, scopeID: scopeID, label: finalLabel)
            let dedupKey = "\(kind):\(scopeID?.lowercased() ?? finalLabel.lowercased())"
            if seen.insert(dedupKey).inserted {
                out.append(normalized)
            }
        }
        return out
    }

    private func linkedToHub(_ session: ChatSession, hub: Hub, agent: Companion.Agent) -> Bool {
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

    func sessionMatchesAgent(_ session: ChatSession, agent targetAgent: Companion.Agent, tagRegistry: ContextTagRegistry? = nil) -> Bool {
        guard session.id != targetAgent.sessionID,
              session.record.automationID == nil,
              session.record.agentID == nil else { return false }
        if targetAgent.isGeneralScope { return true }
        let tags = tagRegistry ?? ContextTags.load()
        let pName = placeName(session)
        for scope in targetAgent.effectiveScopes {
            switch scope.kind {
            case "hub":
                if let hub = hubForScope(scope) {
                    if linkedToHub(session, hub: hub, agent: targetAgent) { return true }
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

    /// Live sessions belonging to `agent`'s scope (excluding sub-threads like sidequests and work threads).
    func matchingSessions(for targetAgent: Companion.Agent, archivedLimit: Int = 40) -> [(session: ChatSession, place: String?)] {
        guard let model else { return [] }
        let tags = ContextTags.load()
        let matching = model.sessions.filter {
            $0.record.sidequestOf == nil && $0.record.workOf == nil && sessionMatchesAgent($0, agent: targetAgent, tagRegistry: tags)
        }.sorted { $0.record.updatedAt > $1.record.updatedAt }
        let active = matching.filter { $0.record.archivedAt == nil }
        let archived = matching.filter { $0.record.archivedAt != nil }.prefix(archivedLimit)
        return (active + archived).map { ($0, placeName($0)) }
    }

    /// Active threads plus up to `archivedLimit` recently archived threads in `agent`'s scope, newest first.
    func scopeThreads(for targetAgent: Companion.Agent, archivedLimit: Int = 40) -> [ScopeThread] {
        guard let model else { return [] }
        let tags = ContextTags.load()
        let matching = model.sessions.filter { sessionMatchesAgent($0, agent: targetAgent, tagRegistry: tags) }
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
                updatedAt: session.record.updatedAt
            )
        }
    }

    /// News it sent to a main thread on the other Mac counts like any other message it hands on.
    func noteDelegation(_ agentID: UUID) { agentRunDelegations[agentID, default: 0] += 1 }

    func prepareAgentDelegation(agentID: UUID, to target: ChatSession) throws -> (name: String, sessionID: UUID)? {
        guard let targetAgent = agents.first(where: { $0.id == agentID }) else { return nil }
        guard target.id != targetAgent.sessionID else {
            throw Failure(status: 400, message: "Can't delegate to \(targetAgent.name)'s own chat.")
        }
        guard target.record.automationID == nil else {
            throw Failure(status: 400, message: "Can't delegate to an automation run.")
        }
        guard sessionMatchesAgent(target, agent: targetAgent) else {
            throw Failure(status: 403, message: "\(targetAgent.name) can only delegate messages to threads in \(targetAgent.scopeLabel).")
        }
        agentRunDelegations[targetAgent.id, default: 0] += 1
        return (name: targetAgent.name, sessionID: targetAgent.sessionID)
    }

    // MARK: - CRUD

    @discardableResult
    func createAgent(_ request: Companion.AgentCreateRequest) throws -> Companion.Agent {
        let name = request.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw Failure(status: 400, message: "Name the Agent.") }

        let kind: String
        let scopeID: String?
        let label: String
        let resolvedScopes: [Companion.AgentScope]?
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
                let cleaned = sanitizeScopes([Companion.AgentScope(kind: rawKind, scopeID: Self.clean(request.scopeID), label: Self.clean(request.scopeLabel) ?? "")])
                if let primary = cleaned.first {
                    kind = primary.kind
                    scopeID = primary.scopeID
                    label = primary.label
                    resolvedScopes = cleaned
                } else {
                    kind = rawKind
                    scopeID = Self.clean(request.scopeID)
                    label = Self.clean(request.scopeLabel) ?? name
                    resolvedScopes = [Companion.AgentScope(kind: kind, scopeID: scopeID, label: label)]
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
        let created = Companion.Agent(
            id: id, name: name, scopeKind: kind, scopeID: scopeID, scopeLabel: label,
            scopes: resolvedScopes,
            sessionID: sessionID, backend: Self.clean(request.backend), model: Self.clean(request.model),
            effort: Self.clean(request.effort), enabled: true, createdAt: Self.wholeSeconds(),
            watchers: Self.sanitizeWatchers(request.watchers)
        )
        agents.append(created)
        let dataRoot = file.deletingLastPathComponent()
        if let hubDir = hubFolder(forAgent: id) {
            AgentMemory.migrateToHubIfNeeded(agentID: id, hubFolder: hubDir, root: dataRoot)
        }
        let memory = AgentMemory.forAgent(id, root: dataRoot)
        memory.ensure(agentName: name, scopeLabel: label, initialInstructions: request.instructions)
        changed()
        return created
    }

    func updateAgent(_ id: UUID, _ request: Companion.AgentUpdateRequest) throws {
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
                let cleaned = sanitizeScopes([Companion.AgentScope(kind: agents[index].scopeKind, scopeID: agents[index].scopeID, label: agents[index].scopeLabel)])
                agents[index].scopes = cleaned.isEmpty ? nil : cleaned
                if let primary = cleaned.first {
                    agents[index].scopeID = primary.scopeID
                    agents[index].scopeLabel = primary.label
                }
            }
        }
        let dataRoot = file.deletingLastPathComponent()
        if let hubDir = hubFolder(forAgent: id) {
            AgentMemory.migrateToHubIfNeeded(agentID: id, hubFolder: hubDir, root: dataRoot)
            AgentMemory.forAgent(id, root: dataRoot).ensure(agentName: agents[index].name, scopeLabel: agents[index].scopeLabel)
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
            AgentMemory.forAgent(id, root: dataRoot).writeInstructions(instructions)
        }
        if let watchers = request.watchers {
            agents[index].watchers = Self.sanitizeWatchers(watchers)
        }
        changed()
    }

    func agentScopesInfo(agentID: UUID) throws -> JSON {
        guard let targetAgent = agents.first(where: { $0.id == agentID }) else {
            throw Failure(status: 404, message: "That Agent is gone.")
        }
        var available: [Companion.AgentScope] = []
        if let model {
            for hub in model.activeHubs.sorted(by: { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }) {
                available.append(.init(kind: "hub", scopeID: hub.id.uuidString, label: hub.name))
            }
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
            "agentID": .string(targetAgent.id.uuidString),
            "agentName": .string(targetAgent.name),
            "isGeneral": .bool(targetAgent.isGeneralScope),
            "scopes": try .value(targetAgent.effectiveScopes),
            "available": try .value(available)
        ]
    }

    private static func sameScope(_ a: Companion.AgentScope, _ b: Companion.AgentScope) -> Bool {
        guard a.kind == b.kind else { return false }
        if let aid = a.scopeID, let bid = b.scopeID {
            return aid.caseInsensitiveCompare(bid) == .orderedSame
        }
        return a.label.caseInsensitiveCompare(b.label) == .orderedSame
    }

    @discardableResult
    func requestAgentScopeChange(agentID: UUID, operation: String, place: String, reason: String?) throws -> JSON {
        guard let targetAgent = agents.first(where: { $0.id == agentID }) else {
            throw Failure(status: 404, message: "That Agent is gone.")
        }
        let op = operation.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard op == "add" || op == "remove" else {
            throw Failure(status: 400, message: "Operation must be add or remove.")
        }
        let rawPlace = place.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawPlace.isEmpty else {
            throw Failure(status: 400, message: "Name the Hub, Studio, or Project to \(op).")
        }
        if rawPlace.caseInsensitiveCompare("general") == .orderedSame || rawPlace.caseInsensitiveCompare("all") == .orderedSame {
            throw Failure(status: 400, message: "Switching an Agent to General (all scopes) must be done in Agent Settings.")
        }
        guard let session = model?.sessions.first(where: { $0.id == targetAgent.sessionID }) else {
            throw Failure(status: 404, message: "\(targetAgent.name)'s chat session wasn't found.")
        }

        let current = targetAgent.effectiveScopes
        let targetScope: Companion.AgentScope
        let afterScopes: [Companion.AgentScope]

        if op == "add" {
            if targetAgent.isGeneralScope {
                throw Failure(status: 409, message: "\(targetAgent.name) is already set to General (all scopes).")
            }
            if let hub = model?.activeHubs.first(where: {
                $0.id.uuidString.caseInsensitiveCompare(rawPlace) == .orderedSame
                    || $0.name.caseInsensitiveCompare(rawPlace) == .orderedSame
            }) {
                targetScope = .init(kind: "hub", scopeID: hub.id.uuidString, label: hub.name)
            } else if let studio = model?.activeStudios.first(where: {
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
                let names = (model?.activeHubs.map(\.name) ?? []) + (model?.activeStudios.map(\.name) ?? []) + (model?.sidebarProjects.map(\.projectName) ?? [])
                let hint = names.isEmpty ? "" : " Available: \(names.joined(separator: ", "))."
                throw Failure(status: 404, message: "No Hub, Studio, or Project named \u{201C}\(rawPlace)\u{201D}.\(hint)")
            }
            if current.contains(where: { Self.sameScope($0, targetScope) }) {
                throw Failure(status: 409, message: "\u{201C}\(targetScope.label)\u{201D} is already in \(targetAgent.name)'s scopes.")
            }
            afterScopes = current + [targetScope]
        } else {
            if targetAgent.isGeneralScope {
                throw Failure(status: 400, message: "\(targetAgent.name) is set to General (all scopes). Switch it to specific scopes in Agent Settings first.")
            }
            guard let matched = current.first(where: {
                $0.label.caseInsensitiveCompare(rawPlace) == .orderedSame
                    || $0.scopeID?.caseInsensitiveCompare(rawPlace) == .orderedSame
            }) else {
                throw Failure(status: 404, message: "\u{201C}\(rawPlace)\u{201D} isn't in \(targetAgent.name)'s scopes (\(targetAgent.allScopesLabel)).")
            }
            guard current.count > 1 else {
                throw Failure(status: 400, message: "Can't remove \(targetAgent.name)'s last remaining scope (switching to General must be done in Agent Settings).")
            }
            targetScope = matched
            afterScopes = current.filter { !Self.sameScope($0, matched) }
        }

        session.ensureHistory()
        let alreadyPending = session.record.items.contains { item in
            item.kind == .approval
                && item.approvalState == .pending
                && item.requestID?["chatterboxApproval"]?.string == "agentScopeChange"
                && item.requestID?["agentID"]?.string == targetAgent.id.uuidString
                && item.requestID?["operation"]?.string == op
                && (try? item.requestID?["scope"]?.decode(Companion.AgentScope.self)).map { Self.sameScope($0, targetScope) } == true
        }
        if alreadyPending {
            throw Failure(status: 409, message: "An approval card to \(op) \u{201C}\(targetScope.label)\u{201D} is already waiting on Shelby.")
        }

        let kindWord = targetScope.kind == "hub" ? "Hub" : targetScope.kind == "studio" ? "Studio" : "Project"
        let ask = op == "add"
            ? "Add \(kindWord) \u{201C}\(targetScope.label)\u{201D} to \(targetAgent.name)'s scopes?"
            : "Remove \(kindWord) \u{201C}\(targetScope.label)\u{201D} from \(targetAgent.name)'s scopes?"
        let cleanReason = Self.clean(reason).map { String($0.prefix(400)) }
        var detailLines = [
            "Current: \(targetAgent.allScopesLabel)",
            "After: \(afterScopes.map(\.label).joined(separator: ", "))"
        ]
        if let cleanReason { detailLines.append("Reason: \(cleanReason)") }
        let payload: JSON = [
            "chatterboxApproval": "agentScopeChange",
            "agentID": .string(targetAgent.id.uuidString),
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
            "agentName": .string(targetAgent.name),
            "operation": .string(op),
            "scope": try .value(targetScope),
            "afterScopes": try .value(afterScopes),
            "message": .string("Requested approval from Shelby to \(op) \(kindWord) \u{201C}\(targetScope.label)\u{201D} \(op == "add" ? "to" : "from") \(targetAgent.name)'s scopes. Wait for Shelby to tap Allow or Deny — nothing has changed yet.")
        ]
    }

    func applyApprovedScopeChange(_ payload: JSON) throws -> String {
        guard payload["chatterboxApproval"]?.string == "agentScopeChange",
              let agentID = payload["agentID"]?.string.flatMap(UUID.init(uuidString:)),
              let op = payload["operation"]?.string,
              let scope = try? payload["scope"]?.decode(Companion.AgentScope.self) else {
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

    // MARK: - Memory & Avatars

    func agentMemory(_ id: UUID) throws -> Companion.AgentMemory {
        guard let item = agents.first(where: { $0.id == id }) else {
            throw Failure(status: 404, message: "That Agent is gone.")
        }
        let memory = AgentMemory.forAgent(item.id, root: file.deletingLastPathComponent())
        let files = memory.listFiles(agentName: item.name, scopeLabel: item.scopeLabel)
        return Companion.AgentMemory(agentID: item.id, directory: memory.directory.path, files: files)
    }

    func writeAgentMemory(_ id: UUID, path: String, content: String) throws -> Companion.AgentMemory {
        guard let item = agents.first(where: { $0.id == id }) else {
            throw Failure(status: 404, message: "That Agent is gone.")
        }
        let memory = AgentMemory.forAgent(item.id, root: file.deletingLastPathComponent())
        do {
            try memory.writeFile(relativePath: path, content: content, agentName: item.name, scopeLabel: item.scopeLabel)
        } catch {
            throw Failure(status: 400, message: error.localizedDescription)
        }
        let files = memory.listFiles(agentName: item.name, scopeLabel: item.scopeLabel)
        return Companion.AgentMemory(agentID: item.id, directory: memory.directory.path, files: files)
    }

    func agentAvatar(_ id: UUID) throws -> Data? {
        guard agents.contains(where: { $0.id == id }) else {
            throw Failure(status: 404, message: "That Agent is gone.")
        }
        return AgentMemory.forAgent(id, root: file.deletingLastPathComponent()).readAvatar()
    }

    func changeOwnAvatar(_ owner: Companion.Agent, restore: Bool, encoded: String?) throws -> String {
        let id = owner.id
        let previous = try agentAvatar(id)
        if restore {
            guard let undo = avatarUndo[id], let current = previous, SHA256.hash(data: current) == undo.applied else {
                throw RuntimeFailure("There\u{2019}s no matching avatar change to undo in this service session.")
            }
            if let data = undo.before { try saveAvatarPNG(data, id: id) }
            else { try deleteAgentAvatar(id) }
            guard try agentAvatar(id) == undo.before else { throw RuntimeFailure("Couldn\u{2019}t verify the restored profile picture.") }
            return "Restored \(owner.name)\u{2019}s previous picture."
        }
        guard let encoded, encoded.utf8.count <= 22_369_624, let data = Data(base64Encoded: encoded),
              data.count <= 16 * 1024 * 1024, let png = Self.normalizeAvatarPNG(data) else {
            throw RuntimeFailure("Choose a valid image up to 16 MB.")
        }
        if previous == png { return "\(owner.name) already uses this picture." }
        try saveAvatarPNG(png, id: id)
        guard try agentAvatar(id) == png else { throw RuntimeFailure("Couldn\u{2019}t verify the saved profile picture.") }
        avatarUndo[id] = (previous, SHA256.hash(data: png))
        return "Updated \(owner.name)\u{2019}s profile picture."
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
            try AgentMemory.forAgent(id, root: file.deletingLastPathComponent()).writeAvatar(normalized)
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
        AgentMemory.forAgent(id, root: file.deletingLastPathComponent()).deleteAvatar()
        avatarUndo[id] = nil
        changed()
    }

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

    // MARK: - Automations & Runs

    func adoptAutomation(_ automationID: UUID, agentID: UUID) throws {
        guard let item = agents.first(where: { $0.id == agentID }) else {
            throw Failure(status: 404, message: "That Agent is gone.")
        }
        var all = ProjectAutomations.load()
        let ids = ProjectAutomations.setAgent(automationID, agent: item, in: &all)
        guard !ids.isEmpty else { throw Failure(status: 404, message: "That automation is gone.") }
        try ProjectAutomations.save(all)
        model?.automationsChanged()
        changed()
    }

    func runAgent(_ id: UUID, automationID: UUID? = nil, skillID: String? = nil) throws {
        guard let item = agents.first(where: { $0.id == id }) else {
            throw Failure(status: 404, message: "That Agent is gone.")
        }
        if let model, model.sessions.contains(where: {
            $0.record.archivedAt == nil && $0.record.agentID == id && $0.record.automationID != nil
                && ($0.isRunning || $0.record.pressureHold != nil)
        }) {
            throw Failure(status: 409, message: "\(item.name) is already running a check.")
        }
        let all = ProjectAutomations.load()
        let owned = ProjectAutomations.routines(in: all).filter { $0.first?.agentID == id }
        let target: ProjectAutomation
        if let rawSkill = skillID.map(SkillCatalog.normalizeSlug), !rawSkill.isEmpty {
            let entry = SkillCatalog.entry(id: rawSkill)
            let skillName = entry?.name ?? SkillCatalog.humanizeSlug(rawSkill)
            let skillPrompt: String
            if let entry {
                skillPrompt = "Run the \u{201C}\(skillName)\u{201D} skill from `\(entry.skillFilePath)`. Read that SKILL.md first and carry out its procedure for \(item.displayScopeLabel), then summarize what you did."
            } else {
                skillPrompt = "Run the \u{201C}\(skillName)\u{201D} skill for \(item.displayScopeLabel), then summarize what you did."
            }
            target = ProjectAutomation(
                id: UUID(), projectFolder: nil, reportSessionID: item.sessionID,
                reportSessionTitle: item.name, agentID: item.id,
                title: skillName, template: .custom,
                instructions: skillPrompt,
                backend: item.backend, model: item.model, effort: item.effort
            )
        } else if let automationID {
            guard let match = owned.first(where: { $0.contains { $0.id == automationID } })?.first else {
                throw Failure(status: 404, message: "That automation doesn't belong to \(item.name).")
            }
            target = match
        } else if let first = owned.first(where: { $0.contains(where: \.enabled) })?.first ?? owned.first?.first {
            target = first
        } else {
            target = ProjectAutomation(
                id: UUID(), projectFolder: nil, reportSessionID: item.sessionID,
                reportSessionTitle: item.name, agentID: item.id,
                title: "Check now", template: .custom,
                instructions: AgentMemory.forAgent(item.id, root: file.deletingLastPathComponent()).read("instructions.md"),
                backend: item.backend, model: item.model, effort: item.effort
            )
        }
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

    @discardableResult
    func recordAgentRunEnded(agentID: UUID, runSessionID: UUID, summary: String?) -> Bool {
        let delegated = agentRunDelegations.removeValue(forKey: agentID) ?? 0
        if let index = agents.firstIndex(where: { $0.id == agentID }) {
            agents[index].lastCheckedAt = Self.wholeSeconds()
            if delegated > 0 {
                agents[index].lastSummary = "\(delegated) delegated"
            } else if let cleaned = Self.clean(summary), !cleaned.lowercased().hasPrefix("no changes") {
                agents[index].lastSummary = TextClip.short(cleaned, limit: 80)
            } else {
                agents[index].lastSummary = "No changes"
            }
            changed()
        }
        return delegated > 0
    }

    // MARK: - Daemon Socket Operations

    func operation(_ body: JSON, agent: Bool) throws -> JSON {
        switch body["action"]?.string ?? "get" {
        case "get":
            return try .value(snapshot())
        case "places":
            // Returns available Hubs, Studios, and Projects as AgentScopes for pickers.
            var scopes: [Companion.AgentScope] = []
            if let model {
                for hub in model.activeHubs.sorted(by: { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }) {
                    scopes.append(.init(kind: "hub", scopeID: hub.id.uuidString, label: hub.name))
                }
                for studio in model.activeStudios.sorted(by: { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }) {
                    scopes.append(.init(kind: "studio", scopeID: studio.id.uuidString, label: studio.name))
                }
                var seenFolders = Set<String>()
                for project in model.sidebarProjects.sorted(by: { $0.projectName.localizedCaseInsensitiveCompare($1.projectName) == .orderedAscending }) {
                    guard let folder = project.record.projectFolder, seenFolders.insert(folder).inserted else { continue }
                    scopes.append(.init(kind: "project", scopeID: folder, label: project.projectName))
                }
            }
            return try .value(scopes)
        case "createAgent", "createAssistant":
            guard !agent else { throw Failure(status: 403, message: "Only Shelby can create an Agent.") }
            guard let request = try? body.decode(Companion.AgentCreateRequest.self) else {
                throw Failure(status: 400, message: "Name the Agent and choose its scope.")
            }
            let created = try createAgent(request)
            var result = try JSON.value(snapshot()).object ?? [:]
            result["agent"] = try .value(created)
            return .object(result)
        case "updateAgent", "updateAssistant":
            guard !agent else { throw Failure(status: 403, message: "Only Shelby can edit an Agent.") }
            let id = try Self.requestID(body)
            guard let request = try? body.decode(Companion.AgentUpdateRequest.self) else {
                throw Failure(status: 400, message: "Invalid Agent changes.")
            }
            try updateAgent(id, request)
            return try .value(snapshot())
        case "deleteAgent", "deleteAssistant":
            guard !agent else { throw Failure(status: 403, message: "Only Shelby can remove an Agent.") }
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
            guard let request = try? body.decode(Companion.AgentMemoryWriteRequest.self) else {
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

    // MARK: - Helpers

    static func wholeSeconds(_ date: Date = Date()) -> Date {
        Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded())
    }

    private static func clean(_ text: String?) -> String? {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }

    private static func requestID(_ body: JSON) throws -> UUID {
        guard let id = body["id"]?.string.flatMap(UUID.init(uuidString:)) else {
            throw Failure(status: 404, message: "That Agent is gone.")
        }
        return id
    }
}
