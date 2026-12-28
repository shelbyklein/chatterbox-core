import Foundation

/// A recurring job for a project, run by the background service in the project's own
/// Automation thread (a Sidechat kept for it), so the project's main chat isn't disturbed.
/// Every run reports what it finds and asks before changing anything.
struct ProjectAutomation: Codable, Identifiable, Equatable {
    enum Template: String, Codable, CaseIterable, Identifiable {
        case wordpress, custom
        var id: String { rawValue }
        var label: String { self == .wordpress ? "Keep WordPress Updated" : "Custom" }
        var defaultTitle: String { self == .wordpress ? "WordPress updates" : "Weekly check" }
        var defaultInstructions: String { self == .wordpress ? ProjectAutomations.wordpressInstructions : "" }
    }

    var id = UUID()
    /// nil means a general routine, independent of every development project.
    var projectFolder: String?
    var reportSessionID: UUID?
    var reportSessionTitle: String?
    /// Desk Agent that owns this routine; nil for Project/General.
    var agentID: UUID? = nil
    var title: String
    var template: Template
    var instructions: String
    /// Calendar weekday: 1 is Sunday, 7 Saturday.
    var weekday: Int = 2
    var hour: Int = 9
    var minute: Int = 0
    var enabled = true
    /// A model preset each run starts with (older automations); `backend`/`model`/`effort`,
    /// when set, are what runs use instead.
    var preset: UUID?
    /// "claude" or "codex"; nil means the project chat's own model backend.
    var backend: String?
    /// The model id; nil means its default.
    var model: String?
    /// nil means the model's default effort.
    var effort: String?
    var createdAt = Date()

    enum CodingKeys: String, CodingKey {
        case id, projectFolder, reportSessionID, reportSessionTitle, agentID, assistantID
        case title, template, instructions, weekday, hour, minute, enabled, preset
        case backend, model, effort, createdAt
    }

    init(
        id: UUID = UUID(), projectFolder: String?, reportSessionID: UUID? = nil,
        reportSessionTitle: String? = nil, agentID: UUID? = nil,
        title: String, template: Template, instructions: String,
        weekday: Int = 2, hour: Int = 9, minute: Int = 0, enabled: Bool = true,
        preset: UUID? = nil, backend: String? = nil, model: String? = nil, effort: String? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id; self.projectFolder = projectFolder; self.reportSessionID = reportSessionID
        self.reportSessionTitle = reportSessionTitle; self.agentID = agentID
        self.title = title; self.template = template; self.instructions = instructions
        self.weekday = weekday; self.hour = hour; self.minute = minute; self.enabled = enabled
        self.preset = preset; self.backend = backend; self.model = model; self.effort = effort
        self.createdAt = createdAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        projectFolder = try c.decodeIfPresent(String.self, forKey: .projectFolder)
        reportSessionID = try c.decodeIfPresent(UUID.self, forKey: .reportSessionID)
        reportSessionTitle = try c.decodeIfPresent(String.self, forKey: .reportSessionTitle)
        agentID = try c.decodeIfPresent(UUID.self, forKey: .agentID) ?? c.decodeIfPresent(UUID.self, forKey: .assistantID)
        title = try c.decode(String.self, forKey: .title)
        template = try c.decode(Template.self, forKey: .template)
        instructions = try c.decode(String.self, forKey: .instructions)
        weekday = try c.decodeIfPresent(Int.self, forKey: .weekday) ?? 2
        hour = try c.decodeIfPresent(Int.self, forKey: .hour) ?? 9
        minute = try c.decodeIfPresent(Int.self, forKey: .minute) ?? 0
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        preset = try c.decodeIfPresent(UUID.self, forKey: .preset)
        backend = try c.decodeIfPresent(String.self, forKey: .backend)
        model = try c.decodeIfPresent(String.self, forKey: .model)
        effort = try c.decodeIfPresent(String.self, forKey: .effort)
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encodeIfPresent(projectFolder, forKey: .projectFolder)
        try c.encodeIfPresent(reportSessionID, forKey: .reportSessionID)
        try c.encodeIfPresent(reportSessionTitle, forKey: .reportSessionTitle)
        try c.encodeIfPresent(agentID, forKey: .agentID)
        try c.encode(title, forKey: .title)
        try c.encode(template, forKey: .template)
        try c.encode(instructions, forKey: .instructions)
        try c.encode(weekday, forKey: .weekday)
        try c.encode(hour, forKey: .hour)
        try c.encode(minute, forKey: .minute)
        try c.encode(enabled, forKey: .enabled)
        try c.encodeIfPresent(preset, forKey: .preset)
        try c.encodeIfPresent(backend, forKey: .backend)
        try c.encodeIfPresent(model, forKey: .model)
        try c.encodeIfPresent(effort, forKey: .effort)
        try c.encode(createdAt, forKey: .createdAt)
    }
}

extension ProjectAutomation {
    var isGeneral: Bool { projectFolder == nil && agentID == nil }
    var isAgent: Bool { agentID != nil }
    var reportingTitle: String { reportSessionTitle ?? title }

    func validateTarget() throws {
        if agentID != nil {
            guard projectFolder == nil, reportSessionID != nil else {
                throw NSError(domain: "AutomationTarget", code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "An Agent automation must target its Agent session, not a project folder."])
            }
            return
        }
        let valid = projectFolder.map { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && reportSessionID == nil && reportSessionTitle == nil }
            ?? (reportSessionID != nil)
        guard valid else { throw NSError(domain: "AutomationTarget", code: 1,
            userInfo: [NSLocalizedDescriptionKey: "Choose General with a reporting session, or a project, for the automation."]) }
    }
}

/// What the service has done with an automation; written only by the service.
struct AutomationRunState: Codable {
    var lastRun: Date?
    var threadID: UUID?
    /// When a scheduled run was skipped because its project or session was gone, and why.
    /// Cleared by the next run that starts.
    var skippedAt: Date?
    var problem: String?
}

enum ProjectAutomations {
    /// The automations, as set in the app (Automations… on a project).
    static var configFile: URL { RuntimePaths.data.appendingPathComponent("Automations.json") }
    /// Their runs, as recorded by the background service.
    static var stateFile: URL { RuntimePaths.data.appendingPathComponent("automation-state.json") }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }()
    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    private struct FileStamp: Equatable {
        let path: String
        let inode: UInt64
        let mtimeSec: Int
        let mtimeNsec: Int
        let size: Int64

        static func of(_ url: URL) -> FileStamp? {
            var st = stat()
            guard stat(url.path, &st) == 0 else { return nil }
            return FileStamp(path: url.path, inode: st.st_ino, mtimeSec: st.st_mtimespec.tv_sec,
                             mtimeNsec: st.st_mtimespec.tv_nsec, size: st.st_size)
        }
    }

    private static let cacheLock = NSLock()
    private nonisolated(unsafe) static var configCache: (stamp: FileStamp, value: [ProjectAutomation])?
    private nonisolated(unsafe) static var stateCache: (stamp: FileStamp, value: [String: AutomationRunState])?

    static func load() -> [ProjectAutomation] {
        let url = configFile
        guard let stamp = FileStamp.of(url) else {
            cacheLock.lock(); configCache = nil; cacheLock.unlock()
            return []
        }
        cacheLock.lock()
        if let cached = configCache, cached.stamp == stamp {
            cacheLock.unlock()
            return cached.value
        }
        cacheLock.unlock()
        guard let data = try? Data(contentsOf: url),
              let decoded = try? decoder.decode([ProjectAutomation].self, from: data) else { return [] }
        cacheLock.lock()
        configCache = (stamp, decoded)
        cacheLock.unlock()
        return decoded
    }

    static func save(_ automations: [ProjectAutomation]) throws {
        for automation in automations { try automation.validateTarget() }
        let url = configFile
        try encoder.encode(automations).write(to: url, options: .atomic)
        let stamp = FileStamp.of(url)
        cacheLock.lock()
        configCache = stamp.map { ($0, automations) }
        cacheLock.unlock()
    }

    static func loadState() -> [String: AutomationRunState] {
        let url = stateFile
        guard let stamp = FileStamp.of(url) else {
            cacheLock.lock(); stateCache = nil; cacheLock.unlock()
            return [:]
        }
        cacheLock.lock()
        if let cached = stateCache, cached.stamp == stamp {
            cacheLock.unlock()
            return cached.value
        }
        cacheLock.unlock()
        guard let data = try? Data(contentsOf: url),
              let decoded = try? decoder.decode([String: AutomationRunState].self, from: data) else { return [:] }
        cacheLock.lock()
        stateCache = (stamp, decoded)
        cacheLock.unlock()
        return decoded
    }

    static func saveState(_ state: [String: AutomationRunState]) throws {
        let url = stateFile
        try encoder.encode(state).write(to: url, options: .atomic)
        let stamp = FileStamp.of(url)
        cacheLock.lock()
        stateCache = stamp.map { ($0, state) }
        cacheLock.unlock()
    }

    // MARK: - The schedule

    /// The latest scheduled time at or before `now`.
    static func latestOccurrence(of automation: ProjectAutomation, before now: Date, calendar: Calendar = .current) -> Date? {
        let parts = DateComponents(hour: automation.hour, minute: automation.minute, weekday: automation.weekday)
        guard let next = calendar.nextDate(after: now, matching: parts, matchingPolicy: .nextTime) else { return nil }
        return calendar.date(byAdding: .day, value: -7, to: next)
    }

    /// The next scheduled time after `now`.
    static func nextOccurrence(of automation: ProjectAutomation, after now: Date = Date(), calendar: Calendar = .current) -> Date? {
        calendar.nextDate(after: now, matching: DateComponents(hour: automation.hour, minute: automation.minute, weekday: automation.weekday),
                          matchingPolicy: .nextTime)
    }

    /// Due once its latest scheduled time has passed since it last ran (or was made). A run
    /// missed while the Mac slept happens once when it wakes, not once per missed week.
    static func isDue(_ automation: ProjectAutomation, state: AutomationRunState?, now: Date = Date()) -> Bool {
        guard automation.enabled, let latest = latestOccurrence(of: automation, before: now) else { return false }
        let handled = [state?.lastRun, state?.skippedAt].compactMap { $0 }.max() ?? automation.createdAt
        return latest > max(handled, automation.createdAt)
    }

    // MARK: - Routines

    /// What a routine's days share: everything but the day, whether it's on, and their own ids.
    private struct RoutineKey: Hashable {
        var projectFolder: String?
        var reportSessionID: UUID?
        var reportSessionTitle: String?
        var agentID: UUID?
        var title: String
        var instructions: String
        var hour: Int
        var minute: Int
        var backend: String?
        var model: String?
        var effort: String?
        var preset: UUID?

        init(_ automation: ProjectAutomation) {
            projectFolder = automation.projectFolder; reportSessionID = automation.reportSessionID; reportSessionTitle = automation.reportSessionTitle
            agentID = automation.agentID
            title = automation.title; instructions = automation.instructions
            hour = automation.hour; minute = automation.minute
            backend = automation.backend; model = automation.model; effort = automation.effort; preset = automation.preset
        }
    }

    /// The automations as routines, as the phone shows them: a routine that runs on several
    /// days is one automation per day, alike but for the day (and whether it's on). Each
    /// routine's days in weekday order; routines in the order they were first set up.
    static func routines(in automations: [ProjectAutomation]) -> [[ProjectAutomation]] {
        var order: [RoutineKey] = []
        var groups: [RoutineKey: [ProjectAutomation]] = [:]
        for automation in automations {
            let key = RoutineKey(automation)
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(automation)
        }
        return order.compactMap { groups[$0]?.sorted { $0.weekday < $1.weekday } }
    }

    /// Changes every day of the routine `id` belongs to: what `change` sets, and its days (a
    /// new day copies the routine; a day left out is deleted). New days and a new time run from
    /// now on. An agent named starts on its default model and effort, as picking it on the Mac
    /// does. `change` is already checked.
    /// Returns the routine's ids after, or nil when there's no such automation.
    static func edit(_ id: UUID, _ change: Companion.AutomationEdit, in automations: inout [ProjectAutomation], now: Date = Date()) -> [UUID]? {
        guard let routine = routines(in: automations).first(where: { $0.contains { $0.id == id } }), let first = routine.first else { return nil }
        var ids = Set(routine.map(\.id))
        if let days = change.days.map({ Set($0) }) {
            // New days go after the routine's others, and run from now on, not for a time already past.
            var at = (automations.lastIndex { ids.contains($0.id) } ?? automations.count - 1) + 1
            for day in days.subtracting(routine.map(\.weekday)).sorted() {
                var copy = first
                copy.id = UUID(); copy.weekday = day; copy.createdAt = now
                copy.enabled = routine.contains(where: \.enabled)
                automations.insert(copy, at: at); at += 1
                ids.insert(copy.id)
            }
            automations.removeAll { ids.contains($0.id) && !days.contains($0.weekday) }
            ids = ids.filter { id in automations.contains { $0.id == id } }
        }
        for index in automations.indices where ids.contains(automations[index].id) {
            if let title = change.title { automations[index].title = title }
            if let instructions = change.instructions { automations[index].instructions = instructions }
            if let hour = change.hour { automations[index].hour = hour }
            if let minute = change.minute { automations[index].minute = minute }
            // A new time runs from now on: one already past today doesn't run the moment it's set.
            if change.hour != nil || change.minute != nil { automations[index].createdAt = now }
            if let enabled = change.enabled { automations[index].enabled = enabled }
            if let agent = change.agent {
                automations[index].backend = agent
                automations[index].model = nil; automations[index].effort = nil; automations[index].preset = nil
            }
        }
        return automations.filter { ids.contains($0.id) }.map(\.id)
    }

    /// Move every weekday together, retaining its IDs, schedule, agent and run state.
    @discardableResult static func setTarget(_ id: UUID, projectFolder: String?, reportTitle: String? = nil,
                                            in automations: inout [ProjectAutomation]) -> [UUID] {
        guard let routine = routines(in: automations).first(where: { $0.contains { $0.id == id } }) else { return [] }
        let ids = Set(routine.map(\.id))
        let reportID = projectFolder == nil ? (routine.first?.reportSessionID ?? UUID()) : nil
        for index in automations.indices where ids.contains(automations[index].id) {
            automations[index].projectFolder = projectFolder
            automations[index].reportSessionID = reportID
            automations[index].reportSessionTitle = projectFolder == nil ? (reportTitle ?? routine.first?.reportSessionTitle ?? routine.first?.title) : nil
            automations[index].agentID = nil
        }
        return routine.map(\.id)
    }

    /// Assign every weekday of a routine to a Hub Agent, routing reports to its persistent session.
    @discardableResult static func setAgent(_ id: UUID, agent: Companion.Agent,
                                            in automations: inout [ProjectAutomation]) -> [UUID] {
        guard let routine = routines(in: automations).first(where: { $0.contains { $0.id == id } }) else { return [] }
        let ids = Set(routine.map(\.id))
        for index in automations.indices where ids.contains(automations[index].id) {
            automations[index].projectFolder = nil
            automations[index].agentID = agent.id
            automations[index].reportSessionID = agent.sessionID
            automations[index].reportSessionTitle = agent.name
        }
        return routine.map(\.id)
    }

    /// "Mondays at 9:00 AM".
    static func scheduleText(_ automation: ProjectAutomation) -> String {
        let day = Calendar.current.weekdaySymbols[max(0, min(6, automation.weekday - 1))]
        var parts = DateComponents(); parts.hour = automation.hour; parts.minute = automation.minute
        let time = Calendar.current.date(from: parts).map { $0.formatted(date: .omitted, time: .shortened) } ?? ""
        return "\(day)s at \(time)"
    }

    static func routineScheduleText(_ automation: ProjectAutomation) -> String {
        let days = routines(in: load()).first { $0.contains { $0.id == automation.id } }?.map(\.weekday) ?? [automation.weekday]
        guard days.count > 1 else { return scheduleText(automation) }
        let calendar = Calendar.current
        let time = calendar.date(from: DateComponents(hour: automation.hour, minute: automation.minute))?.formatted(date: .omitted, time: .shortened) ?? ""
        let label = days.count == 7 ? "Every day" : days.map { calendar.shortWeekdaySymbols[$0 - 1] }.joined(separator: ", ")
        return "\(label) at \(time)"
    }

    // MARK: - What a run says

    /// The message each run sends to the Automation thread.
    static func message(for automation: ProjectAutomation, manual: Bool, now: Date = Date(),
                        agent: Companion.Agent? = nil) -> String {
        if let agent {
            let memory = AgentMemory.forAgent(agent.id)
            memory.ensure(agentName: agent.name, scopeLabel: agent.scopeLabel)
            return agentRunInstructions(automation.instructions, title: automation.title,
                                        agent: agent, memory: memory, manual: manual, now: now)
        }
        return """
        Automation run: \(automation.title) (\(manual ? "started by hand" : "weekly"), \(now.formatted(date: .abbreviated, time: .shortened))).

        \(automation.instructions.trimmingCharacters(in: .whitespacesAndNewlines))

        Rules for every automation run:
        - Report what you found first, and ask before changing anything: ask with your question tool and wait for my answer.
        - Never change staging or production without my explicit approval, for that environment.
        - Back up before you change anything, and say where the backup is.
        - If there's nothing to do, say so in one line.
        """
    }

    /// Scoped instructions for a Hub Agent automation run, including its isolated memory folder.
    static func agentRunInstructions(_ configured: String, title: String,
                                     agent: Companion.Agent,
                                     memory: AgentMemory, manual: Bool, now: Date = Date()) -> String {
        let body = configured.trimmingCharacters(in: .whitespacesAndNewlines)
        return """
        Agent run: \(agent.name) — \(title) (\(manual ? "started by hand" : "scheduled"), \(now.formatted(date: .abbreviated, time: .shortened))).
        Scope: \(agent.scopeLabel) (\(agent.scopeKind))

        \(body.isEmpty ? "Check your configured sources and keep \(agent.scopeLabel) memory and active threads accurate and up to date." : body)

        Your isolated memory (\(memory.directory.path)):
        \(memory.promptText())

        Rules for this Agent run:
        - Maintain your project memory file (`\(memory.directory.appendingPathComponent("projects.md").path)`) on every run: keep `## Current Projects` and `## Past Projects` accurate with each project's name, status, linked Chatterbox thread ID & title, external source references (ClickUp/email/GitHub), key stakeholders, and concise durable context. Move completed or archived projects into `## Past Projects` with their completion date and outcome so you always remember past work.
        - Delegate new updates to the right thread when possible: whenever you pull new data (an email reply, ClickUp comment/status change, proof feedback, new asset/link, deadline change, or resolved blocker) that belongs to a project with an **active (non-archived) Chatterbox thread**, send a concise, factual summary straight to that thread with `tell "<CHAT_ID>" "<what arrived, who sent it, when, and any verified links>"`. Keep delegated messages informational (never tell another thread to act outbound without Shelby's approval), never `tell` archived threads, and record what you delegated in `projects.md` or `reported.md` so you never send the same update twice.
        - \(Prompts.spaceNewsInstructions)
        - Never act outbound: do not send emails, post comments, mutate ClickUp/GitHub, or publish anything without Shelby's explicit approval.
        - Update your memory folder (`projects.md`, `notes/`, `progress/`, `index.md`) when you learn durable context or checkpoints. Keep `instructions.md` unchanged unless Shelby asked.
        - End with a tight 1–4 bullet summary of what changed (including any updates delegated to project threads), or `No changes.` if nothing changed.
        """
    }

    static let wordpressInstructions = """
        Keep this project's WordPress site up to date, safely.
        1. Find the local SKD Studio copy of this site (under /Users/shelbyklein/Studio unless this project says otherwise) and confirm its local URL.
        2. With WP-CLI, list available core, plugin and theme updates (wp core check-update, wp plugin list --update=available, wp theme list --update=available). Flag major-version jumps, abandoned plugins and anything with security fixes.
        3. Report the list and ask which updates to apply.
        4. When I approve: export the local database (wp db export) and note the backup path, apply the approved updates locally, then check that the front page and wp-admin load without PHP errors and that the debug log is clean.
        5. Report the results, then ask before applying the same updates to staging or production. Use this project's established deploy workflow (for example RunCloud), back up the live site first, and verify it afterwards.
        """
}
