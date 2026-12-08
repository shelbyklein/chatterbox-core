import SwiftUI

/// A project's automations: what each does, when it runs, and its thread. Opened from a
/// project's right-click menu (Automations…).
struct AutomationsSheet: View {
    let projectFolder: String?
    let projectName: String
    let assistant: Companion.DeskAssistant?
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var automations: [ProjectAutomation] = []
    @State private var state: [String: AutomationRunState] = [:]
    @State private var editing: UUID?
    /// The automation whose row's trash was clicked, waiting on Delete's confirmation.
    @State private var confirmingDelete: UUID?
    @State private var problem: String?
    @State private var running: UUID?

    init(projectFolder: String?, projectName: String, assistant: Companion.DeskAssistant? = nil, initiallyEditing: UUID? = nil) {
        self.projectFolder = assistant != nil ? nil : projectFolder
        self.projectName = assistant?.name ?? projectName
        self.assistant = assistant
        _editing = State(initialValue: initiallyEditing)
    }

    private var mine: [ProjectAutomation] {
        if let assistant {
            return automations.filter { $0.assistantID == assistant.id }
        }
        return automations.filter { $0.assistantID == nil && $0.projectFolder == projectFolder }
    }

    private var adoptableRoutines: [ProjectAutomation] {
        guard let assistant else { return [] }
        return ProjectAutomations.routines(in: automations)
            .compactMap(\.first)
            .filter { $0.assistantID != assistant.id }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Automations").font(.title2.weight(.semibold))
                    Text(projectName).foregroundStyle(.secondary)
                }
                Spacer()
                if let assistant, !adoptableRoutines.isEmpty {
                    Menu {
                        ForEach(adoptableRoutines) { routine in
                            Button(routine.title) { adopt(routine, into: assistant) }
                        }
                    } label: { Label("Adopt Existing", systemImage: "tray.and.arrow.down") }
                    .fixedSize()
                }
                Menu {
                    ForEach((projectFolder == nil || assistant != nil) ? [.custom] : ProjectAutomation.Template.allCases) { template in
                        Button(template.label) { add(template) }
                    }
                } label: { Label("Add Automation", systemImage: "plus") }
                .fixedSize()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(20)
            Divider()
            if mine.isEmpty {
                ContentUnavailableView {
                    Label("No automations yet", systemImage: "clock.arrow.circlepath")
                } description: {
                    Text(assistant != nil
                         ? "Add scheduled checks for \(assistant?.name ?? "this Assistant"). Each run uses its isolated memory, updates Desk cards in scope, and stays quiet when nothing changed."
                         : projectFolder == nil ? "A general automation runs on a schedule and reports to its own session, with no project required." : "An automation runs on a schedule as a sidequest of this project's main session, with the agent and model you pick. Each run reports back to the session, asks before changing anything, and then archives itself.")
                } actions: {
                    Button((projectFolder == nil || assistant != nil) ? "Add Automation" : "Keep WordPress Updated") { add((projectFolder == nil || assistant != nil) ? .custom : .wordpress) }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Form {
                    ForEach(mine) { automation in
                        Section { row(automation) }
                    }
                }
                .formStyle(.grouped)
            }
            if let problem {
                Text(problem).font(.callout).foregroundStyle(.orange).padding(.horizontal, 20).padding(.bottom, 12)
            }
        }
        .frame(width: 640, height: 620)
        .task { reload() }
        // Changed or run from the phone: read again, so the next change here doesn't save over it.
        .onChange(of: model.automationsRevision) { reload() }
    }

    @ViewBuilder
    private func row(_ automation: ProjectAutomation) -> some View {
        let isEditing = editing == automation.id
        HStack(alignment: .firstTextBaseline) {
            Toggle(isOn: binding(automation, \.enabled)) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(automation.title).font(.headline)
                    Text(statusLine(automation)).font(.caption).foregroundStyle(Color.metadata)
                }
            }
            .toggleStyle(.switch)
            Spacer()
            Button(running == automation.id ? "Starting\u{2026}" : "Run Now") { runNow(automation) }
                .disabled(running != nil || !RuntimeClient.usesDaemon)
                .help(RuntimeClient.usesDaemon ? "Run it now, as its schedule would" : "Run Now needs Chatterbox's background service, which isn't running")
                .accessibilityHint(RuntimeClient.usesDaemon ? "" : "Needs Chatterbox's background service, which isn't running")
            if let thread = state[automation.id.uuidString]?.threadID, model.sessions.contains(where: { $0.id == thread }) {
                Button("Last Run") { model.selectedID = thread; dismiss() }
                    .help("Open the last run's sidequest (archived once it reported back)")
            }
            Button(isEditing ? "Done" : "Edit") { editing = isEditing ? nil : automation.id }
            // Delete from the list (Shelby, 2026-12-08), not only inside Edit; it asks first.
            Button { confirmingDelete = automation.id } label: { Image(systemName: "trash") }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help("Delete this automation")
                .accessibilityLabel("Delete \(automation.title)")
                .accessibilityIdentifier("automation-delete-\(automation.id.uuidString)")
        }
        .confirmationDialog("Delete \u{201C}\(automation.title)\u{201D}?",
                            isPresented: Binding(get: { confirmingDelete == automation.id }, set: { if !$0 { confirmingDelete = nil } }),
                            titleVisibility: .visible) {
            Button("Delete Automation", role: .destructive) { delete(automation) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("\(ProjectAutomations.scheduleText(automation)) runs stop. Its past runs stay in their sessions.")
        }
        if isEditing {
            if assistant == nil {
                Picker("Scope", selection: Binding(get: { current(automation).projectFolder ?? "" }, set: { move(automation, to: $0.isEmpty ? nil : $0) })) {
                    Text("General").tag("")
                    ForEach(projectFolders, id: \.self) { folder in Text(projectLabel(folder)).tag(folder) }
                }
            }
            if automation.isGeneral || automation.isAssistant {
                LabeledContent("Reports to", value: automation.reportingTitle)
                Button(automation.isAssistant ? "Open Assistant Chat" : "Open Reporting Session") { openReport(automation) }
            }
            TextField("Name", text: binding(automation, \.title))
            Picker("Every", selection: binding(automation, \.weekday)) {
                ForEach(1...7, id: \.self) { day in Text(Calendar.current.weekdaySymbols[day - 1]).tag(day) }
            }
            DatePicker("At", selection: Binding(get: { time(automation) }, set: { setTime(automation, $0) }),
                       displayedComponents: .hourAndMinute)
            AutomationModelPicker(automation: current(automation), projectBackend: projectBackend) { change in
                guard let index = automations.firstIndex(where: { $0.id == automation.id }) else { return }
                change(&automations[index])
                commit()
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("What each run does").font(.subheadline)
                TextEditor(text: binding(automation, \.instructions))
                    .font(.callout)
                    .frame(minHeight: 160)
                Text(automation.isAssistant
                     ? "Runs with \(assistant?.name ?? "this Assistant")'s isolated memory, updates Desk cards in scope (new cards always land in To do), suggests Done when sources finish, and stays quiet when nothing changed."
                     : "Every run also follows these rules: report first and ask before changing anything, never touch staging or production without your approval, and back up first. Its report goes to \(automation.isGeneral ? automation.reportingTitle : "this project’s session"), and the run archives itself.")
                    .font(.caption).foregroundStyle(Color.metadata)
            }
            HStack {
                Spacer()
                Button("Delete Automation", role: .destructive) { delete(automation) }
            }
        }
    }

    private func statusLine(_ automation: ProjectAutomation) -> String {
        var parts = [ProjectAutomations.scheduleText(automation), AutomationModelPicker.summary(automation, projectBackend: projectBackend)]
        if automation.enabled, let next = ProjectAutomations.nextOccurrence(of: automation) {
            parts.append("next \(next.formatted(date: .abbreviated, time: .shortened))")
        } else if !automation.enabled {
            parts.append("paused")
        }
        if let last = state[automation.id.uuidString]?.lastRun {
            parts.append("last ran \(last.formatted(.relative(presentation: .named)))")
        }
        // Why Run Now is dimmed, where it is.
        if !RuntimeClient.usesDaemon { parts.append("Run Now needs the background service") }
        return parts.joined(separator: " \u{00B7} ")
    }

    // MARK: - Changes

    private func reload() {
        automations = ProjectAutomations.load()
        state = ProjectAutomations.loadState()
    }

    /// Saves this project's automations; other projects' are kept as saved (the phone may
    /// have changed them since).
    private func commit() {
        automations = ProjectAutomations.load().filter { $0.projectFolder != projectFolder } + mine
        do { try ProjectAutomations.save(automations); problem = nil }
        catch { problem = "Couldn't save: \(error.localizedDescription)" }
    }

    private func binding<Value>(_ automation: ProjectAutomation, _ key: WritableKeyPath<ProjectAutomation, Value>) -> Binding<Value> {
        Binding(get: {
            automations.first { $0.id == automation.id }?[keyPath: key] ?? automation[keyPath: key]
        }, set: { value in
            guard let index = automations.firstIndex(where: { $0.id == automation.id }) else { return }
            automations[index][keyPath: key] = value
            commit()
        })
    }

    private func time(_ automation: ProjectAutomation) -> Date {
        let current = automations.first { $0.id == automation.id } ?? automation
        return Calendar.current.date(from: DateComponents(hour: current.hour, minute: current.minute)) ?? Date()
    }

    private func setTime(_ automation: ProjectAutomation, _ date: Date) {
        guard let index = automations.firstIndex(where: { $0.id == automation.id }) else { return }
        let parts = Calendar.current.dateComponents([.hour, .minute], from: date)
        automations[index].hour = parts.hour ?? 9
        automations[index].minute = parts.minute ?? 0
        commit()
    }

    private func current(_ automation: ProjectAutomation) -> ProjectAutomation {
        automations.first { $0.id == automation.id } ?? automation
    }

    /// The agent the project's chat uses: a new automation starts on it.
    private var projectBackend: Backend {
        if let assistant, let preferred = assistant.backend.flatMap(Backend.init(rawValue:)) { return preferred }
        guard projectFolder != nil else { return Backend(rawValue: AppPreferences.defaults.string(forKey: "defaultBackend") ?? "") ?? .claude }
        return model.activeSessions.first { $0.record.projectFolder == projectFolder && $0.record.worktreeOf == nil && $0.record.sidechatOf == nil }?.record.backend ?? .claude
    }

    private func add(_ template: ProjectAutomation.Template) {
        var automation = ProjectAutomation(projectFolder: projectFolder, title: template.defaultTitle, template: template,
                                           instructions: template.defaultInstructions)
        // Opens editing, with the agent and model to pick right away.
        if let assistant {
            automation.projectFolder = nil
            automation.assistantID = assistant.id
            automation.reportSessionID = assistant.sessionID
            automation.reportSessionTitle = assistant.name
            automation.backend = assistant.backend ?? projectBackend.rawValue
            automation.model = assistant.model
            automation.effort = assistant.effort
        } else {
            if projectFolder == nil { automation.reportSessionID = UUID(); automation.reportSessionTitle = automation.title }
            automation.backend = projectBackend.rawValue
        }
        automations.append(automation)
        editing = automation.id
        commit()
    }

    private func adopt(_ routine: ProjectAutomation, into assistant: Companion.DeskAssistant) {
        var all = ProjectAutomations.load()
        _ = ProjectAutomations.setAssistant(routine.id, assistant: assistant, in: &all)
        do { try ProjectAutomations.save(all); reload(); problem = nil }
        catch { problem = error.localizedDescription }
    }

    private var projectFolders: [String] {
        Array(Set(model.activeSessions.filter { $0.record.worktreeOf == nil && $0.record.sidechatOf == nil }.compactMap { $0.record.projectFolder } + [projectFolder].compactMap { $0 })).sorted()
    }
    private func projectLabel(_ folder: String) -> String {
        model.activeSessions.first { $0.record.projectFolder == folder }?.projectName ?? URL(fileURLWithPath: folder).lastPathComponent
    }
    private func move(_ automation: ProjectAutomation, to folder: String?) {
        var all = ProjectAutomations.load()
        ProjectAutomations.setTarget(automation.id, projectFolder: folder, in: &all)
        do { try ProjectAutomations.save(all); reload(); problem = "Moved to \(folder.map(projectLabel) ?? "General")." }
        catch { problem = error.localizedDescription }
    }
    private func openReport(_ automation: ProjectAutomation) {
        Task {
            do {
                let result = try await RuntimeClient.shared.request("automationReportSession", body: ["id": .string(automation.id.uuidString)])
                if let id = result["threadID"]?.string.flatMap(UUID.init(uuidString:)) {
                    for _ in 0..<20 where !model.sessions.contains(where: { $0.id == id }) { try? await Task.sleep(for: .milliseconds(150)) }
                    model.selectedID = id; dismiss()
                }
            } catch { problem = error.localizedDescription }
        }
    }

    private func delete(_ automation: ProjectAutomation) {
        automations.removeAll { $0.id == automation.id }
        editing = nil
        commit()
    }

    private func runNow(_ automation: ProjectAutomation) {
        running = automation.id
        Task {
            defer { running = nil }
            do {
                let reply = try await RuntimeClient.shared.request("runAutomation", body: ["id": .string(automation.id.uuidString)])
                reload()
                if let id = reply["threadID"]?.string.flatMap(UUID.init(uuidString:)) {
                    // The new thread reaches the sidebar with the next list update.
                    for _ in 0..<20 where !model.sessions.contains(where: { $0.id == id }) { try? await Task.sleep(for: .milliseconds(150)) }
                    model.selectedID = id
                    dismiss()
                }
            } catch {
                problem = error.localizedDescription
            }
        }
    }
}

private struct AutomationScope: Identifiable {
    var folder: String?
    var assistant: Companion.DeskAssistant? = nil
    var id: String { assistant.map { "assistant:\($0.id.uuidString)" } ?? folder ?? "general" }
}

/// Master schedule overview grouped by Assistants · Projects · General.
struct AutomationsCenter: View {
    @Environment(AppModel.self) private var model
    @AppStorage("themeBackground") private var theme = "standard"
    @State private var routines: [ProjectAutomation] = []
    @State private var runs: [String: AutomationRunState] = [:]
    @State private var editingTarget: AutomationScope?
    @State private var problem: String?
    /// The automation whose agent and model are being picked.
    @State private var pickingModel: UUID?
    private var assistants: [Companion.DeskAssistant] { DeskModel.shared.snapshot?.assistants ?? [] }
    private var assistantGroups: [Companion.DeskAssistant] {
        let idsWithRoutines = Set(routines.compactMap(\.assistantID))
        return assistants.filter { idsWithRoutines.contains($0.id) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
    private var projectFoldersWithRoutines: [String] {
        Array(Set(routines.filter { $0.assistantID == nil }.compactMap(\.projectFolder)))
            .sorted { name($0).localizedStandardCompare(name($1)) == .orderedAscending }
    }
    private var generalRoutines: [ProjectAutomation] {
        routines.filter { $0.assistantID == nil && $0.projectFolder == nil }
    }
    private var projects: [String] { Array(Set(model.activeSessions.filter { $0.record.worktreeOf == nil && $0.record.sidechatOf == nil }.compactMap { $0.record.projectFolder })).sorted { name($0).localizedStandardCompare(name($1)) == .orderedAscending } }
    private func name(_ folder: String?) -> String {
        guard let folder else { return "General" }
        return model.activeSessions.first { $0.record.projectFolder == folder }?.projectName ?? URL(fileURLWithPath: folder).lastPathComponent
    }
    private func reload() { routines = ProjectAutomations.routines(in: ProjectAutomations.load()).compactMap(\.first); runs = ProjectAutomations.loadState() }
    /// A project's own agent: what an automation uses when it names none.
    private func projectBackend(_ folder: String?, assistant: Companion.DeskAssistant? = nil) -> Backend {
        if let assistant, let preferred = assistant.backend.flatMap(Backend.init(rawValue:)) { return preferred }
        guard folder != nil else { return Backend(rawValue: AppPreferences.defaults.string(forKey: "defaultBackend") ?? "") ?? .claude }
        return model.activeSessions.first { $0.record.projectFolder == folder && $0.record.worktreeOf == nil && $0.record.sidechatOf == nil }?.record.backend ?? .claude
    }
    private func change(_ id: UUID, _ edit: (inout ProjectAutomation) -> Void) {
        var all = ProjectAutomations.load()
        guard let routine = ProjectAutomations.routines(in: all).first(where: { $0.contains { $0.id == id } }) else { return }
        let ids = Set(routine.map(\.id))
        for index in all.indices where ids.contains(all[index].id) { edit(&all[index]) }
        do { try ProjectAutomations.save(all); problem = nil; reload() }
        catch { problem = error.localizedDescription }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                VStack(alignment: .leading) {
                    Text("Automations").font(.largeTitle.bold())
                    Text("Assistants, projects, and general routines · \(routines.count) total · \(routines.filter(\.enabled).count) enabled")
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Menu {
                    if !assistants.isEmpty {
                        Section("Desk Assistants") {
                            ForEach(assistants) { assistant in
                                Button(assistant.name) { editingTarget = AutomationScope(folder: nil, assistant: assistant) }
                            }
                        }
                    }
                    Button("General") { editingTarget = AutomationScope(folder: nil) }
                    if !projects.isEmpty {
                        Divider()
                        ForEach(projects, id: \.self) { folder in
                            Button(name(folder)) { editingTarget = AutomationScope(folder: folder) }
                        }
                    }
                } label: { Label("Add Automation", systemImage: "plus") }
            }
            if let problem { Text(problem).font(.callout).foregroundStyle(.orange) }
            if routines.isEmpty {
                ContentUnavailableView("No automations yet", systemImage: "clock.arrow.circlepath",
                    description: Text("Choose a Desk Assistant, General, or a project with Add Automation to create a routine."))
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 16) {
                        if !assistantGroups.isEmpty {
                            Text("Assistants").font(.caption.weight(.semibold)).foregroundStyle(.secondary).textCase(.uppercase)
                            ForEach(assistantGroups) { assistant in
                                groupCard(title: assistant.name, subtitle: assistant.scopeLabel,
                                          items: routines.filter { $0.assistantID == assistant.id },
                                          backend: projectBackend(nil, assistant: assistant)) {
                                    editingTarget = AutomationScope(folder: nil, assistant: assistant)
                                }
                            }
                        }
                        if !projectFoldersWithRoutines.isEmpty {
                            Text("Projects").font(.caption.weight(.semibold)).foregroundStyle(.secondary).textCase(.uppercase)
                            ForEach(projectFoldersWithRoutines, id: \.self) { folder in
                                groupCard(title: name(folder), subtitle: nil,
                                          items: routines.filter { $0.assistantID == nil && $0.projectFolder == folder },
                                          backend: projectBackend(folder)) {
                                    editingTarget = AutomationScope(folder: folder)
                                }
                            }
                        }
                        if !generalRoutines.isEmpty {
                            Text("General").font(.caption.weight(.semibold)).foregroundStyle(.secondary).textCase(.uppercase)
                            groupCard(title: "General", subtitle: nil,
                                      items: generalRoutines,
                                      backend: projectBackend(nil)) {
                                editingTarget = AutomationScope(folder: nil)
                            }
                        }
                    }
                }
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Theme.background(theme) ?? Color(nsColor: .windowBackgroundColor))
        .sheet(item: $editingTarget, onDismiss: reload) { target in
            AutomationsSheet(projectFolder: target.folder, projectName: target.assistant?.name ?? name(target.folder), assistant: target.assistant)
                .environment(model)
        }
        .task {
            DeskModel.shared.refresh()
            while !Task.isCancelled { reload(); do { try await Task.sleep(for: .seconds(15)) } catch { return } }
        }
        .onChange(of: model.automationsRevision) { reload() }
    }

    @ViewBuilder
    private func groupCard(title: String, subtitle: String?, items: [ProjectAutomation], backend: Backend, manage: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                HStack(spacing: 8) {
                    Text(title).font(.title3.bold())
                    if let subtitle {
                        Text(subtitle)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 7).padding(.vertical, 2)
                            .background(Capsule().fill(Color.primary.opacity(0.07)))
                    }
                }
                Spacer()
                Button("Manage", action: manage)
            }
            ForEach(items) { routine in
                HStack {
                    Image(systemName: routine.enabled ? "clock" : "pause.circle").foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(routine.title).font(.headline)
                        Text(ProjectAutomations.routineScheduleText(routine) + (routine.enabled ? "" : " · Paused"))
                            .font(.callout).foregroundStyle(.secondary)
                        if routine.isGeneral || routine.isAssistant {
                            Text("Reports to \(routine.reportingTitle)").font(.caption).foregroundStyle(.secondary)
                        }
                        if routine.enabled, let next = ProjectAutomations.nextOccurrence(of: routine) {
                            Text("Next: \(next.formatted(date: .abbreviated, time: .shortened))").font(.caption).foregroundStyle(.secondary)
                        }
                        if let last = latestRun(routine)?.lastRun {
                            Text("Last run: \(last.formatted(date: .abbreviated, time: .shortened))").font(.caption).foregroundStyle(.secondary)
                        }
                        if routine.enabled, let skip = skipped(routine) {
                            Label("Can't run: \(skip.problem) Skipped \(skip.at.formatted(date: .abbreviated, time: .shortened)); it tries again at its next time.",
                                  systemImage: "exclamationmark.triangle.fill")
                                .font(.caption).foregroundStyle(.orange)
                                .accessibilityIdentifier("automation-problem")
                        }
                    }
                    Spacer()
                    Button { pickingModel = routine.id } label: {
                        Label(AutomationModelPicker.summary(routine, projectBackend: backend), systemImage: "cpu")
                    }
                    .help("Choose the agent, model and effort that do this automation's work")
                    .accessibilityLabel("Model for \(routine.title)")
                    .popover(isPresented: Binding(get: { pickingModel == routine.id }, set: { if !$0 { pickingModel = nil } })) {
                        Form {
                            AutomationModelPicker(automation: routines.first { $0.id == routine.id } ?? routine,
                                                  projectBackend: backend) { edit in change(routine.id, edit) }
                        }
                        .formStyle(.grouped)
                        .frame(width: 340)
                        .fixedSize(horizontal: false, vertical: true)
                    }
                    if let report = routine.reportSessionID {
                        Button(routine.isAssistant ? "Open Assistant" : "Open Session") { openReport(routine, report: report) }
                            .help("Reports to \(routine.reportingTitle)")
                    }
                    if let thread = latestRun(routine)?.threadID, model.sessions.contains(where: { $0.id == thread }) {
                        Button("Open Thread") { model.showingAutomations = false; model.selectedID = thread }
                    }
                }
            }
        }
        .padding(18)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Color.primary.opacity(0.12)))
    }
    private func latestRun(_ routine: ProjectAutomation) -> AutomationRunState? {
        let days = ProjectAutomations.routines(in: ProjectAutomations.load()).first { $0.contains { $0.id == routine.id } } ?? [routine]
        return days.compactMap { runs[$0.id.uuidString] }.max { ($0.lastRun ?? .distantPast) < ($1.lastRun ?? .distantPast) }
    }
    /// Its latest skipped run, when no run has started since (its project or session is gone).
    private func skipped(_ routine: ProjectAutomation) -> (at: Date, problem: String)? {
        let days = ProjectAutomations.routines(in: ProjectAutomations.load()).first { $0.contains { $0.id == routine.id } } ?? [routine]
        let states = days.compactMap { runs[$0.id.uuidString] }
        let lastRun = states.compactMap(\.lastRun).max() ?? .distantPast
        guard let skip = states.filter({ $0.skippedAt != nil && $0.problem != nil }).max(by: { $0.skippedAt! < $1.skippedAt! }),
              let at = skip.skippedAt, let problem = skip.problem, at > lastRun else { return nil }
        return (at, problem)
    }
    private func openReport(_ routine: ProjectAutomation, report: UUID) {
        Task {
            do {
                _ = try await RuntimeClient.shared.request("automationReportSession", body: ["id": .string(routine.id.uuidString)])
                for _ in 0..<20 where !model.sessions.contains(where: { $0.id == report }) { try? await Task.sleep(for: .milliseconds(150)) }
                model.showingAutomations = false
                model.selectedID = report
            } catch { problem = error.localizedDescription }
        }
    }

}

/// An automation's agent, model and effort, each run's own; a preset fills all three.
struct AutomationModelPicker: View {
    let automation: ProjectAutomation
    let projectBackend: Backend
    let change: ((inout ProjectAutomation) -> Void) -> Void

    private var backend: Backend { Self.backend(of: automation, projectBackend: projectBackend) }

    static func backend(of automation: ProjectAutomation, projectBackend: Backend) -> Backend {
        automation.backend.flatMap(Backend.init(rawValue:))
            ?? (automation.model == nil ? automation.preset.flatMap { id in ModelPresets.shared.presets.first { $0.id == id }?.backend } : nil)
            ?? projectBackend
    }

    /// "Codex · GPT-5.5 · High": who does the work, for the automation's row.
    static func summary(_ automation: ProjectAutomation, projectBackend: Backend) -> String {
        if automation.model == nil, automation.backend == nil, let id = automation.preset,
           let preset = ModelPresets.shared.presets.first(where: { $0.id == id }) { return preset.title }
        let backend = backend(of: automation, projectBackend: projectBackend)
        let model: String = switch backend {
        case .claude: automation.model.flatMap { m in ClaudeModels.shared.models.first { $0.value == m }?.displayName } ?? automation.model ?? "Default model"
        case .codex: automation.model.flatMap { m in CodexAppServer.shared.models.first { $0.model == m }?.displayName } ?? automation.model ?? "Default model"
        case .gemini: automation.model.map { GeminiModels.shared.name($0) } ?? "Default model"
        }
        return ([backend.label, model] + [automation.effort.map(RuntimePaths.effortLabel)].compactMap { $0 })
            .joined(separator: " \u{00B7} ")
    }
    private var claudeModels: [ClaudeCodeModel] { ClaudeModels.shared.models }
    private var codexModels: [CodexModelInfo] { CodexAppServer.shared.models.filter { !$0.hidden || $0.model == automation.model } }
    private var efforts: [String] {
        switch backend {
        case .claude: claudeModels.first { $0.value == (automation.model ?? "default") }?.efforts ?? []
        case .codex: codexModels.first { $0.model == automation.model }?.efforts ?? codexModels.first(where: \.isDefault)?.efforts ?? []
        case .gemini: GeminiModels.shared.efforts
        }
    }

    var body: some View {
        Picker("Agent", selection: Binding(get: { backend }, set: { new in
            change { $0.backend = new.rawValue; $0.model = nil; $0.effort = nil; $0.preset = nil }
        })) {
            Text("Claude").tag(Backend.claude)
            Text("Codex").tag(Backend.codex)
            Text("Gemini").tag(Backend.gemini)
        }
        .pickerStyle(.segmented)
        Picker("Model", selection: Binding(get: { automation.model ?? "" }, set: { new in
            change { $0.backend = backend.rawValue; $0.model = new.isEmpty ? nil : new; $0.effort = nil; $0.preset = nil }
        })) {
            Text("Default").tag("")
            switch backend {
            case .claude: ForEach(claudeModels.filter { $0.value != "default" }) { Text($0.displayName).tag($0.value) }
            case .codex: ForEach(codexModels) { Text($0.displayName).tag($0.model) }
            case .gemini: ForEach(GeminiModels.shared.models) { Text($0.name).tag($0.id) }
            }
        }
        if !efforts.isEmpty {
            Picker("Effort", selection: Binding(get: { automation.effort ?? "" }, set: { new in
                change { $0.backend = backend.rawValue; $0.effort = new.isEmpty ? nil : new; $0.preset = nil }
            })) {
                Text("Default").tag("")
                ForEach(efforts, id: \.self) { Text(RuntimePaths.effortLabel($0)).tag($0) }
            }
        }
    }
}
