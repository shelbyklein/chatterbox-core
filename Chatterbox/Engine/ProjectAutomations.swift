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
    /// Set only on the in-memory copy used for a manual Desk run, never saved to config.
    var deskSourceCheck: Bool? = nil
    var deskSourceCheckIncludeNew: Bool? = nil

    enum CodingKeys: String, CodingKey {
        case id, projectFolder, reportSessionID, reportSessionTitle, agentID, assistantID
        case title, template, instructions, weekday, hour, minute, enabled, preset
        case backend, model, effort, createdAt, deskSourceCheck, deskSourceCheckIncludeNew
    }

    init(
        id: UUID = UUID(), projectFolder: String?, reportSessionID: UUID? = nil,
        reportSessionTitle: String? = nil, agentID: UUID? = nil,
        title: String, template: Template, instructions: String,
        weekday: Int = 2, hour: Int = 9, minute: Int = 0, enabled: Bool = true,
        preset: UUID? = nil, backend: String? = nil, model: String? = nil, effort: String? = nil,
        createdAt: Date = Date(), deskSourceCheck: Bool? = nil, deskSourceCheckIncludeNew: Bool? = nil
    ) {
        self.id = id; self.projectFolder = projectFolder; self.reportSessionID = reportSessionID
        self.reportSessionTitle = reportSessionTitle; self.agentID = agentID
        self.title = title; self.template = template; self.instructions = instructions
        self.weekday = weekday; self.hour = hour; self.minute = minute; self.enabled = enabled
        self.preset = preset; self.backend = backend; self.model = model; self.effort = effort
        self.createdAt = createdAt; self.deskSourceCheck = deskSourceCheck
        self.deskSourceCheckIncludeNew = deskSourceCheckIncludeNew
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
        deskSourceCheck = try c.decodeIfPresent(Bool.self, forKey: .deskSourceCheck)
        deskSourceCheckIncludeNew = try c.decodeIfPresent(Bool.self, forKey: .deskSourceCheckIncludeNew)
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
        try c.encodeIfPresent(deskSourceCheck, forKey: .deskSourceCheck)
        try c.encodeIfPresent(deskSourceCheckIncludeNew, forKey: .deskSourceCheckIncludeNew)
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
    /// The configured intake used by this Desk. Exact identity only: never run an unrelated
    /// maintenance routine because its instructions happen to mention mail or tasks.
    /// The routine the Desk's Check for updates runs: the one it used last (remembered, so a
    /// rename doesn't lose it: "ClickUp + Outlook morning priorities" became "USAA Updates" on
    /// 2026-11-19 and the check stopped), else the one by that name, else the one that reads
    /// ClickUp and Outlook.
    static let deskSourceKey = "deskSourceRoutineID"
    static func deskSourceRoutine(in automations: [ProjectAutomation]) throws -> [ProjectAutomation] {
        let all = routines(in: automations)
        let defaults = AppPreferences.defaults
        if let saved = defaults.string(forKey: deskSourceKey),
           let routine = all.first(where: { $0.contains { $0.id.uuidString == saved } }) {
            return routine
        }
        var matches = all.filter {
            $0.first?.title.trimmingCharacters(in: .whitespacesAndNewlines)
                .caseInsensitiveCompare("ClickUp + Outlook morning priorities") == .orderedSame
        }
        if matches.isEmpty {
            matches = all.filter { routine in
                let text = routine.first?.instructions ?? ""
                return text.localizedCaseInsensitiveContains("ClickUp") && text.localizedCaseInsensitiveContains("Outlook")
            }
        }
        guard matches.count == 1, let routine = matches.first, let first = routine.first else {
            throw NSError(domain: "DeskSources", code: 1, userInfo: [NSLocalizedDescriptionKey:
                matches.isEmpty ? "Set up a routine in Automations that reads ClickUp and Outlook first." : "More than one routine reads ClickUp and Outlook. Keep one source-check routine before checking from the Desk."])
        }
        defaults.set(first.id.uuidString, forKey: deskSourceKey)
        return routine
    }

    /// One always-on Desk run (plans/always-on-desk.md): just the changes the watchers saw, with
    /// the Desk's memory, instead of re-reading every source. Same rules as a source check.
    static func deskEventInstructions(_ configured: String, events: [DeskEvent], memory: DeskMemory) -> String {
        let list = events.enumerated().map { index, event in
            var lines = ["\(index + 1). [\(event.kind)] \(event.title)"]
            if let link = event.link { lines.append("   Link: \(link)") }
            if !event.detail.isEmpty { lines.append(event.detail.split(separator: "\n").map { "   " + $0 }.joined(separator: "\n")) }
            lines.append("   Source ref: \(event.source):\(event.sourceEventID)")
            return lines.joined(separator: "\n")
        }.joined(separator: "\n\n")
        return """
            Always-on Desk run: \(events.count) change\(events.count == 1 ? "" : "s") since the last run. Handle only these; don't re-read every source.

            \(list)

            Your memory (\(memory.directory.path)):
            \(memory.promptText())

            Your standing rules, from the configured routine:
            \(configured.trimmingCharacters(in: .whitespacesAndNewlines))

            For this run:
            - For each change: find the Desk task it belongs to (`desk list --json`, by source reference), and update its source status, or add a genuinely new task with its verified source. A comment or status change on a known task is an update, not a new task.
            - Check drafts in Ready against the sources already in scope. Only count a verified outgoing message from Shelby matching the draft, recipient or task, and time after preparation. Never infer a send from a missing draft. For an exact match, include its `task` ID and `"status": "sent"` in `updates` without resume. Check every card currently in On hold (including Waiting for response). Only use `"resume": true` when a later incoming reply or independent resolution unblocks a card. Include the task ID, concise status and verified source reference when available. Never auto-complete or archive it. Never resume just because Shelby sent the message that started the wait.
            - Prepare, don't act outbound: never send or draft-send email, post comments, or change ClickUp. Clear Yes tasks start by themselves.
            - Keep notes for next time in your memory folder: what you learned about Shelby in `notes/`, per-task progress in `progress/<task>.md`, with a line in `index.md`. Keep `instructions.md` as is unless Shelby asks.
            - If something needs Shelby now (she's asked something, or a deadline is within 48 hours), tell her with `desk notify --urgent "<one line>"`; otherwise `desk notify "<one line>"` for the morning digest, or nothing if it isn't worth her attention. Check `reported.md` first and don't repeat what she's already been told.
            - To check back later, set `desk remind <task> --at "<when>" --note "<what to check>"`.
            - Then submit the manifest as a source check does (below). Zero items is fine.

            \(deskSourceInstructions("", includeNew: true))
            """
    }

    static func deskSourceInstructions(_ configured: String, includeNew: Bool) -> String {
        """
        \(configured)

        This manual run is Check for updates from the Desk. \(includeNew ? "Find new source tasks as well as updates to existing Desk cards." : "Check existing Desk cards only; do not add new tasks.")
        - Read only the sources/accounts covered by the configured instructions above. Do not change ClickUp, send/draft email, publish, install anything, or perform the tasks themselves.
        - Use each source's last verified coverage checkpoint in the existing reports. A last-requested or last-run timestamp is NOT a coverage checkpoint. If a previous pull was partial, resume from the last verified checkpoint; report inaccessible sources and never advance their checkpoint.
        - Read `desk list --json` before adding anything. Compare its complete `tasks` inventory, including in-progress, waiting-for-Shelby, On hold, Review, silenced and Done tasks; never compare only incoming cards. De-duplicate by source reference, or sender/subject/date when no ID exists; preserve existing tasks and board columns. Update source status and verified links with `desk source REF --status STATUS --url URL --task DESK_ID`. Warn about mismatches; do not complete or archive existing tasks.
        - Check drafts in Ready against the sources already in scope. Only count a verified outgoing message from Shelby matching the draft, recipient or task, and time after preparation. Never infer a send from a missing draft. For an exact match, include its `task` ID and `"status": "sent"` in `updates` without resume. Check every card currently in On hold (including Waiting for response). Only use `"resume": true` when a later incoming reply or independent resolution unblocks a card. Include the task ID, concise status and verified source reference when available. Never auto-complete or archive it. Never resume just because Shelby sent the message that started the wait.
        - For genuinely new tasks, preserve the verified source reference/title/link, propose the correct place and score preparation confidence yes/no with a reason. Clear, bounded preparation is Yes even when publication, sending or follow-up needs final approval; score No only for a real blocker to preparation or an outbound-only task with no useful preparatory deliverable. Outbound approval remains required. Never invent IDs, links, successful coverage or new work when nothing changed.
        - Keep each card short: `text` is the action in a few words ("Format the Tactical Plan deck"); `note` is one plain sentence under 140 characters saying who asked and when, and the one thing to know ("Nicole, Nov 24 10:35: make it cohesive, highlights per objective."). Leave out sources, links, evidence and coverage notes: the source fields and the report carry those.
        - Parse each individual actionable request into its own Desk item. A summary in this chat is not delivery. Write a JSON manifest with `items` (Desk add fields: text, place, note, origin, originTitle, originURL, confidence, reason), `updates` (Desk source fields: ref, status, title, url, task, replyFrom, resume), and `unavailable` (source names/reasons that could not be fully checked). Use an empty array for any empty group. Do not invent source IDs; when unavailable, preserve sender, subject and date in the note and reuse the exact existing item rather than creating another.
        - Save the manifest to a local file, then run `desk ingest FILE`. It applies the individual items/updates and returns the persisted receipt. Include every source that could not be checked in `unavailable`; zero new items is valid when nothing changed. Correct validation errors and retry the same manifest safely. Do not call the check successful unless ingestion succeeds with no unavailable sources. Leave existing verified checkpoints unchanged for every partial source.
        - End with the receipt's counts and any unavailable sources. The service dismisses a successful check; do not ask Shelby to open another report chat or start a reporting reply.
        """
    }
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

    /// Assign every weekday of a routine to a Desk Agent, routing reports to its persistent session.
    @discardableResult static func setAgent(_ id: UUID, agent: Companion.DeskAgent,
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
                        agent: Companion.DeskAgent? = nil) -> String {
        if let agent {
            let memory = DeskMemory.forAgent(agent.id)
            memory.ensure(agentName: agent.name, scopeLabel: agent.scopeLabel)
            return agentRunInstructions(automation.instructions, title: automation.title,
                                        agent: agent, memory: memory, manual: manual, now: now)
        }
        return """
        Automation run: \(automation.title) (\(manual ? "started by hand" : "weekly"), \(now.formatted(date: .abbreviated, time: .shortened))).

        \(automation.instructions.trimmingCharacters(in: .whitespacesAndNewlines))

        Rules for every automation run:
        - Before adding work, read `desk list --json` and compare the complete `tasks` inventory across every column, including work in progress, waiting for Shelby, Review, silenced and Done. Reuse existing tasks by source identity (or verified sender/subject/date without an ID); update source status with `desk source`, preserving their thread and column. A changed title or an unfinished source is not a new task.
        - When adding email or ClickUp work to the Desk, preserve its source: `desk add ... --source email:<message id>` or `--source clickup:<task id or link>`, with `--source-title` and `--source-url` for the verified original web link. Report source status using `desk source <ref> --status "<status>" --url "<verified link>"`. Never invent an ID or URL; if the source provides neither, retain sender, subject and date in the note and explicitly report that a direct link is unavailable. Do not send email or change ClickUp to obtain a link.
        - Report what you found first, and ask before changing anything: ask with your question tool and wait for my answer.
        - Never change staging or production without my explicit approval, for that environment.
        - Back up before you change anything, and say where the backup is.
        - If there's nothing to do, say so in one line.
        """
    }

    /// Scoped instructions for a Desk Agent automation run, including its isolated memory folder.
    static func agentRunInstructions(_ configured: String, title: String,
                                     agent: Companion.DeskAgent,
                                     memory: DeskMemory, manual: Bool, now: Date = Date()) -> String {
        let body = configured.trimmingCharacters(in: .whitespacesAndNewlines)
        return """
        Desk Agent run: \(agent.name) — \(title) (\(manual ? "started by hand" : "scheduled"), \(now.formatted(date: .abbreviated, time: .shortened))).
        Scope: \(agent.scopeLabel) (\(agent.scopeKind))

        \(body.isEmpty ? "Check your configured sources and keep \(agent.scopeLabel) Desk cards accurate and up to date." : body)

        Your isolated memory (\(memory.directory.path)):
        \(memory.promptText())

        Rules for this Agent run:
        - Start by inspecting `desk list --mine --json` (and `desk list --json` if checking for cross-scope duplicates). The JSON includes both `tasks` in your scope and `threads` (active and recently archived Chatterbox threads in \(agent.scopeLabel)). Update existing cards instead of creating duplicates.
        - Maintain your project memory file (`\(memory.directory.appendingPathComponent("projects.md").path)`) on every run: keep `## Current Projects` and `## Past Projects` accurate with each project's name, status, Desk task ID, linked Chatterbox thread ID & title, external source references (ClickUp/email/GitHub), key stakeholders, and concise durable context. Move completed or archived projects into `## Past Projects` with their completion date and outcome so you always remember past work.
        - Delegate new updates to the right thread when possible: whenever you pull new data (an email reply, ClickUp comment/status change, proof feedback, new asset/link, deadline change, or resolved blocker) that belongs to a project with an **active (non-archived) Chatterbox thread** (from `projects.md` or `desk list --mine --json`'s `tasks`/`threads`), send a concise, factual summary straight to that thread with `tell "<CHAT_ID>" "<what arrived, who sent it, when, and any verified links>"`. Keep delegated messages informational (never tell another thread to act outbound without Shelby's approval), never `tell` archived threads, and record what you delegated in `projects.md` or `reported.md` so you never send the same update twice.
        - To update an existing card in your scope, use `desk update <TASK_ID> [--note ...] [--append-note ...] [--goal ...] [--hold [reason] | --resume]`.
        - To add a genuinely new task (when no matching card or active thread already covers it), use `desk add "Short action" --note "One concise line" [--source ...] [--source-title ...] [--source-url ...]`. Cards you add automatically tag \(agent.scopeLabel) and land in To do waiting for Shelby (never auto-started).
        - If an upstream source (ClickUp, email, GitHub, etc.) marks a tracked card complete, run `desk suggest-done <TASK_ID> --reason "Short explanation"` so Shelby gets a one-tap Mark Done button — never close or delete cards silently.
        - Check drafts in Ready against the sources already in scope. Only count a verified outgoing message from Shelby matching the draft, recipient or task, and time after preparation. Never infer a send from a missing draft. Run `desk source --task <TASK_ID> --status sent` for a confirmed send. Her own send starts Waiting for response. Use `--resume` only for a subsequent reply or independent resolution, and `tell` its active thread if it has one.
        - Never act outbound: do not send emails, post comments, mutate ClickUp/GitHub, or publish anything without Shelby's explicit approval.
        - Update your memory folder (`projects.md`, `notes/`, `progress/`, `index.md`) when you learn durable context or checkpoints. Keep `instructions.md` unchanged unless Shelby asked.
        - Only call `desk notify --urgent "..."` if something genuinely needs Shelby now or is due within 48 hours.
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
