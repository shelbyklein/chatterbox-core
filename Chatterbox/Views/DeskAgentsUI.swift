import AppKit
import Observation
import SwiftUI
import UniformTypeIdentifiers

struct DeskAgentsSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let desk: DeskModel
    let places: [Companion.DeskPlace]
    let onOpenChat: (UUID) -> Void
    let onOpenAutomations: (Companion.DeskAgent) -> Void

    @State private var adding = false
    @State private var editing: Companion.DeskAgent?
    @State private var migrating = false

    private var canMigrateLegacyUSAA: Bool {
        desk.agents.isEmpty && (try? ProjectAutomations.deskSourceRoutine(in: ProjectAutomations.load())) != nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Desk Agents").font(.title2.weight(.semibold))
                    Text("Scoped Agents keep your shared Desk organized without mixing accounts or rules.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button { adding = true } label: { Label("New Agent", systemImage: "plus") }
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(20)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if canMigrateLegacyUSAA {
                        HStack(spacing: 12) {
                            Image(systemName: "sparkles").font(.title3).foregroundStyle(Color.accentColor)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Migrate existing USAA Updates routine").font(.headline)
                                Text("Turns your current Desk source routine and memory into a scoped USA Archery Agent.")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button(migrating ? "Migrating…" : "Migrate") {
                                migrating = true
                                Task {
                                    _ = await desk.migrateUSAAUpdates()
                                    migrating = false
                                }
                            }
                            .disabled(migrating)
                            .buttonStyle(.borderedProminent)
                        }
                        .padding(14)
                        .background(RoundedRectangle(cornerRadius: 12).fill(Color.accentColor.opacity(0.10)))
                        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.accentColor.opacity(0.28), lineWidth: 1))
                    }

                    if desk.agents.isEmpty {
                        ContentUnavailableView {
                            Label("No Desk Agents yet", systemImage: "person.2")
                        } description: {
                            Text("Create an Agent for a Studio (like USA Archery or PlayCase), a project, or General work. Each gets its own chat, isolated memory, and automations.")
                        } actions: {
                            Button("New Agent") { adding = true }
                        }
                        .padding(.vertical, 32)
                    } else {
                        ForEach(desk.agents) { agent in
                            let running = agent.isRunning == true || desk.runningAgents.contains(agent.id)
                            HStack(alignment: .top, spacing: 12) {
                                DeskAgentAvatar(agent: agent, size: 34)
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(spacing: 8) {
                                        Text(agent.name).font(.headline)
                                        Text(agent.displayScopeLabel)
                                            .font(.caption2.weight(.medium))
                                            .foregroundStyle(.secondary)
                                            .padding(.horizontal, 7).padding(.vertical, 2)
                                            .background(Capsule().fill(Color.primary.opacity(0.07)))
                                            .help(agent.allScopesLabel)
                                        if !agent.enabled {
                                            Text("Paused").font(.caption2).foregroundStyle(.orange)
                                        }
                                    }
                                    let status = [
                                        agent.lastCheckedAt.map { "Checked \(DeskText.ago($0))" },
                                        agent.lastSummary,
                                        "\(agent.automationCount ?? 0) automation\((agent.automationCount ?? 0) == 1 ? "" : "s")"
                                    ].compactMap { $0 }.joined(separator: " \u{00B7} ")
                                    Text(status).font(.caption).foregroundStyle(Color.metadata)
                                }
                                Spacer(minLength: 8)
                                HStack(spacing: 6) {
                                    Button {
                                        Task { await desk.runAgent(agent.id) }
                                    } label: {
                                        if running { ProgressView().controlSize(.mini) }
                                        else { Text("Check now") }
                                    }
                                    .controlSize(.small)
                                    .disabled(running)
                                    Button("Automations") { onOpenAutomations(agent) }
                                        .controlSize(.small)
                                    Button("Chat") { onOpenChat(agent.sessionID) }
                                        .controlSize(.small)
                                        .buttonStyle(.borderedProminent)
                                    Button { editing = agent } label: { Image(systemName: "slider.horizontal.3") }
                                        .controlSize(.small)
                                        .help("Edit Agent settings and standing instructions")
                                }
                            }
                            .padding(14)
                            .background(RoundedRectangle(cornerRadius: 12).fill(Color.primary.opacity(0.04)))
                            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.10), lineWidth: 1))
                        }
                    }
                }
                .padding(20)
            }
        }
        .frame(width: 660, height: 500)
        .sheet(isPresented: $adding) {
            DeskAgentEditorSheet(existing: nil, initialPlace: nil, places: places, desk: desk)
                .environment(model)
        }
        .sheet(item: $editing) { agent in
            DeskAgentEditorSheet(existing: agent, initialPlace: nil, places: places, desk: desk)
                .environment(model)
        }
    }
}

struct DeskAgentEditorSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let existing: Companion.DeskAgent?
    let initialPlace: Companion.DeskPlace?
    let places: [Companion.DeskPlace]
    let desk: DeskModel

    @State private var name = ""
    @State private var isGeneral = true
    @State private var selectedScopes: [Companion.DeskAgentScope] = []
    @State private var backend = ""
    @State private var instructions = ""
    @State private var enabled = true
    @State private var watchers: [Companion.DeskAgentWatcher] = []
    @State private var editingWatcher: Companion.DeskAgentWatcher?
    @State private var saving = false
    @State private var avatarImage: NSImage?
    @State private var pendingAvatarData: Data?
    @State private var pendingRemoveAvatar = false
    @State private var editingTools = false
    @State private var toolSummaryText = ""

    private var studioPlaces: [Companion.DeskPlace] { places.filter { $0.kind == "studio" && $0.id != nil } }
    private var projectFolders: [(name: String, folder: String)] {
        model.sidebarProjects.compactMap { s in s.record.projectFolder.map { (s.projectName, $0) } }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(existing == nil ? "New Desk Agent" : "Edit \(existing?.name ?? "Agent")")
                    .font(.title3.weight(.semibold))
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(saving ? "Saving…" : "Save") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(saving || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || (!isGeneral && selectedScopes.isEmpty))
            }
            .padding(18)
            Divider()
            Form {
                HStack(spacing: 14) {
                    ZStack {
                        if let avatarImage {
                            Image(nsImage: avatarImage)
                                .resizable()
                                .aspectRatio(contentMode: .fill)
                        } else {
                            Circle().fill(Color.accentColor.opacity(0.14))
                            Image(systemName: "person.crop.circle")
                                .font(.system(size: 24))
                                .foregroundStyle(Color.accentColor)
                        }
                    }
                    .frame(width: 52, height: 52)
                    .clipShape(Circle())
                    .overlay(Circle().strokeBorder(Color.primary.opacity(0.14), lineWidth: 1))

                    VStack(alignment: .leading, spacing: 4) {
                        Text("Profile picture").font(.subheadline.weight(.medium))
                        HStack(spacing: 8) {
                            Button("Choose Image…") { pickAvatarImage() }
                                .controlSize(.small)
                            if avatarImage != nil {
                                Button("Remove", role: .destructive) {
                                    avatarImage = nil
                                    pendingAvatarData = nil
                                    pendingRemoveAvatar = true
                                }
                                .controlSize(.small)
                            }
                        }
                    }
                }
                TextField("Name", text: $name, prompt: Text("e.g. USA Archery Agent"))
                Section("Scopes") {
                    Toggle("General (all hubs, studios & projects)", isOn: $isGeneral)
                    if !isGeneral {
                        if !model.activeHubs.isEmpty {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("Hubs")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                ForEach(model.activeHubs) { hub in
                                    let scope = Companion.DeskAgentScope(kind: "hub", scopeID: hub.id.uuidString, label: hub.name)
                                    scopeCheckboxRow(scope: scope, icon: hub.kind == .tagBacked ? "books.vertical" : "atom")
                                }
                            }
                        }
                        if !projectFolders.isEmpty {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("Projects")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                ForEach(projectFolders, id: \.folder) { item in
                                    let scope = Companion.DeskAgentScope(kind: "project", scopeID: item.folder, label: item.name)
                                    scopeCheckboxRow(scope: scope, icon: "folder")
                                }
                            }
                        }
                        if selectedScopes.isEmpty {
                            Text("Select a Hub or Project, or turn on General.")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        } else if selectedScopes.count == 1 {
                            Text(selectedScopes[0].kind == "hub"
                                 ? "Lives at \(selectedScopes[0].label)'s Hub root (agent/) and covers every Space & Thread inside it."
                                 : "Covers threads, Desk cards, watchers, and tools for \(selectedScopes[0].label).")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            Text("\(selectedScopes.count) scopes selected · Primary (default folder & Desk place): \(selectedScopes[0].label).")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                Picker("Model", selection: $backend) {
                    Text("Default").tag("")
                    ForEach(Backend.allCases) { item in
                        Text(item.label).tag(item.rawValue)
                    }
                }
                if let existing {
                    Toggle("Enabled", isOn: $enabled)
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Tools & Skills").font(.subheadline)
                            Text(toolSummaryText.isEmpty ? "Inherits from \(existing.allScopesLabel)" : toolSummaryText)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Configure…") { editingTools = true }
                            .controlSize(.small)
                    }
                }
                Section {
                    if watchers.isEmpty {
                        Text("No watchers yet. Add an Email or Assigned Threads watcher so this Agent stays in sync and asks you when something needs your call.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach($watchers) { $watcher in
                            HStack(alignment: .center, spacing: 10) {
                                Toggle("", isOn: $watcher.enabled)
                                    .labelsHidden()
                                    .toggleStyle(.switch)
                                    .controlSize(.mini)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(watcher.name)
                                        .font(.subheadline.weight(.medium))
                                    Text(watcher.summaryLine)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    if let problem = watcher.lastProblem, !problem.isEmpty {
                                        Text(problem)
                                            .font(.caption2)
                                            .foregroundStyle(.orange)
                                            .lineLimit(2)
                                    } else if let checked = watcher.lastCheckedAt {
                                        Text("Checked \(checked.formatted(.relative(presentation: .named)))")
                                            .font(.caption2)
                                            .foregroundStyle(.tertiary)
                                    }
                                }
                                Spacer(minLength: 4)
                                if let existing {
                                    Button("Check") {
                                        let wid = watcher.id
                                        Task { await desk.checkAgentWatchers(existing.id, watcherID: wid) }
                                    }
                                    .controlSize(.small)
                                }
                                Button("Edit") {
                                    editingWatcher = watcher
                                }
                                .controlSize(.small)
                                Button(role: .destructive) {
                                    let wid = watcher.id
                                    watchers.removeAll { $0.id == wid }
                                } label: {
                                    Image(systemName: "trash")
                                }
                                .buttonStyle(.borderless)
                                .help("Remove watcher")
                            }
                            .padding(.vertical, 2)
                        }
                    }
                    Menu {
                        Button {
                            let fresh = Companion.DeskAgentWatcher.defaultOutlookEmail(
                                name: watchers.contains { $0.kind != "assignedThreads" } ? "Email Watcher \(watchers.count + 1)" : "Email Watcher"
                            )
                            watchers.append(fresh)
                            editingWatcher = fresh
                        } label: {
                            Label("Email Watcher", systemImage: "envelope")
                        }
                        Button {
                            let fresh = Companion.DeskAgentWatcher.defaultAssignedThreads(
                                name: watchers.contains { $0.kind == "assignedThreads" } ? "Assigned Threads \(watchers.count + 1)" : "Assigned Threads"
                            )
                            watchers.append(fresh)
                            editingWatcher = fresh
                        } label: {
                            Label("Assigned Threads Watcher", systemImage: "bubble.left.and.text.bubble.right")
                        }
                    } label: {
                        Label("Add Watcher", systemImage: "plus")
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .controlSize(.small)
                } header: {
                    Text("Watchers")
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text("Standing instructions (instructions.md)").font(.subheadline)
                    TextEditor(text: $instructions)
                        .font(.callout)
                        .frame(minHeight: 140)
                    Text("New cards from this Agent always land in To do waiting for you, and completed upstream items use Suggest Done.")
                        .font(.caption).foregroundStyle(Color.metadata)
                }
                if let existing {
                    HStack {
                        Spacer()
                        Button("Remove Agent", role: .destructive) {
                            Task {
                                await desk.deleteAgent(existing.id)
                                dismiss()
                            }
                        }
                    }
                }
            }
            .formStyle(.grouped)
        }
        .frame(width: 560, height: 640)
        .sheet(isPresented: $editingTools, onDismiss: { refreshToolSummary() }) {
            if let existing {
                ToolsSheet.agent(existing, folder: agentFolder(for: existing))
                    .environment(model)
            }
        }
        .sheet(item: $editingWatcher) { draft in
            DeskAgentWatcherEditorSheet(watcher: draft) { updated in
                if let idx = watchers.firstIndex(where: { $0.id == updated.id }) {
                    watchers[idx] = updated
                } else {
                    watchers.append(updated)
                }
            }
        }
        .onAppear {
            if let existing {
                name = existing.name
                let existingScopes = existing.effectiveScopes
                isGeneral = existingScopes.isEmpty
                selectedScopes = existingScopes
                backend = existing.backend ?? ""
                instructions = existing.instructions ?? ""
                enabled = existing.enabled
                watchers = existing.watchers ?? []
                if let data = DeskMemory.forAgent(existing.id).readAvatar() {
                    avatarImage = NSImage(data: data)
                }
                refreshToolSummary()
            } else if let initialPlace {
                name = "\(initialPlace.name) Agent"
                if initialPlace.kind == "hub", let hid = initialPlace.id?.uuidString {
                    isGeneral = false
                    selectedScopes = [Companion.DeskAgentScope(kind: "hub", scopeID: hid, label: initialPlace.name)]
                } else if initialPlace.kind == "studio", let sid = initialPlace.id?.uuidString {
                    isGeneral = false
                    selectedScopes = [Companion.DeskAgentScope(kind: "studio", scopeID: sid, label: initialPlace.name)]
                } else if initialPlace.kind == "project",
                          let folder = model.sidebarProjects.first(where: { $0.id == initialPlace.id || $0.projectName.caseInsensitiveCompare(initialPlace.name) == .orderedSame })?.record.projectFolder {
                    isGeneral = false
                    selectedScopes = [Companion.DeskAgentScope(kind: "project", scopeID: folder, label: initialPlace.name)]
                } else {
                    isGeneral = true
                    selectedScopes = []
                }
            }
        }
    }

    private func isScopeSelected(_ scope: Companion.DeskAgentScope) -> Bool {
        selectedScopes.contains { matchesScope($0, scope) }
    }

    private func matchesScope(_ a: Companion.DeskAgentScope, _ b: Companion.DeskAgentScope) -> Bool {
        guard a.kind == b.kind else { return false }
        if let aid = a.scopeID, let bid = b.scopeID {
            return aid.caseInsensitiveCompare(bid) == .orderedSame
        }
        return a.label.caseInsensitiveCompare(b.label) == .orderedSame
    }

    private func toggleScope(_ scope: Companion.DeskAgentScope, selected: Bool) {
        if selected {
            if !isScopeSelected(scope) { selectedScopes.append(scope) }
        } else {
            selectedScopes.removeAll { matchesScope($0, scope) }
        }
    }

    private func makePrimary(_ scope: Companion.DeskAgentScope) {
        guard let idx = selectedScopes.firstIndex(where: { matchesScope($0, scope) }), idx > 0 else { return }
        let item = selectedScopes.remove(at: idx)
        selectedScopes.insert(item, at: 0)
    }

    @ViewBuilder
    private func scopeCheckboxRow(scope: Companion.DeskAgentScope, icon: String) -> some View {
        let checked = isScopeSelected(scope)
        let isPrimary = checked && selectedScopes.count > 1 && selectedScopes.first.map { matchesScope($0, scope) } == true
        HStack(spacing: 8) {
            Toggle(isOn: Binding(
                get: { checked },
                set: { toggleScope(scope, selected: $0) }
            )) {
                HStack(spacing: 6) {
                    Image(systemName: icon)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(scope.label)
                        .font(.subheadline)
                }
            }
            .toggleStyle(.checkbox)
            Spacer(minLength: 4)
            if isPrimary {
                Text("Primary")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.accentColor.opacity(0.14)))
            } else if checked && selectedScopes.count > 1 {
                Button("Make Primary") { makePrimary(scope) }
                    .buttonStyle(.borderless)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func save() {
        saving = true
        let scopesToSave: [Companion.DeskAgentScope] = isGeneral ? [] : selectedScopes
        let primary = scopesToSave.first
        let kind = primary?.kind ?? "general"
        let scopeID = primary?.scopeID
        let label: String
        if scopesToSave.isEmpty {
            label = "General"
        } else if scopesToSave.count == 1 {
            label = scopesToSave[0].label
        } else {
            label = scopesToSave.map(\.label).joined(separator: ", ")
        }
        Task {
            defer { saving = false }
            let targetID: UUID?
            if let existing {
                await desk.updateAgent(existing.id, .init(
                    name: name, scopeKind: kind, scopeID: scopeID, scopeLabel: label,
                    scopes: scopesToSave,
                    backend: backend.isEmpty ? "" : backend, enabled: enabled,
                    instructions: instructions, watchers: watchers
                ))
                targetID = existing.id
            } else {
                let created = await desk.createAgent(.init(
                    name: name, scopeKind: kind, scopeID: scopeID, scopeLabel: label,
                    scopes: scopesToSave,
                    backend: backend.isEmpty ? nil : backend,
                    instructions: instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : instructions,
                    watchers: watchers.isEmpty ? nil : watchers
                ))
                targetID = created?.id
            }
            if let targetID {
                if let data = pendingAvatarData {
                    await desk.setAgentAvatar(targetID, data: data)
                } else if pendingRemoveAvatar {
                    await desk.deleteAgentAvatar(targetID)
                }
            }
            dismiss()
        }
    }

    private func agentFolder(for agent: Companion.DeskAgent) -> String? {
        guard let primary = agent.primaryScope else { return nil }
        if primary.kind == "hub", let hid = primary.scopeID, let id = UUID(uuidString: hid) {
            return model.hub(id)?.folder
        }
        if primary.kind == "studio", let sid = primary.scopeID, let id = UUID(uuidString: sid) {
            return model.studio(id)?.folder
        }
        if primary.kind == "project", let path = primary.scopeID, !path.isEmpty {
            return path
        }
        return nil
    }

    private func refreshToolSummary() {
        guard let existing else { toolSummaryText = ""; return }
        let set = ToolScopes.load()[ToolScope.agent(existing.id).key]
        guard let set, !set.isEmpty else { toolSummaryText = ""; return }
        var parts: [String] = []
        let enabledServers = set.servers.filter(\.enabled).count
        if enabledServers > 0 { parts.append("\(enabledServers) server\(enabledServers == 1 ? "" : "s")") }
        if !set.skills.isEmpty { parts.append("\(set.skills.count) skill\(set.skills.count == 1 ? "" : "s")") }
        if !set.skillFolders.isEmpty { parts.append("\(set.skillFolders.count) skill folder\(set.skillFolders.count == 1 ? "" : "s")") }
        let overrides = set.off.count + set.on.count
        if overrides > 0 { parts.append("\(overrides) override\(overrides == 1 ? "" : "s")") }
        toolSummaryText = parts.isEmpty ? "" : parts.joined(separator: " \u{00B7} ")
    }

    private func pickAvatarImage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.prompt = "Choose"
        guard panel.runModal() == .OK, let url = panel.url,
              let data = try? Data(contentsOf: url),
              let image = NSImage(data: data) else { return }
        avatarImage = image
        pendingAvatarData = data
        pendingRemoveAvatar = false
    }
}

struct DeskAgentWatcherEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State var watcher: Companion.DeskAgentWatcher
    let onSave: (Companion.DeskAgentWatcher) -> Void

    @State private var useActiveHours = false
    @State private var startHour = 8
    @State private var endHour = 18
    @State private var vipText = ""
    @State private var ignoreText = ""
    @State private var keywordsText = ""

    private static let intervalChoices = [1, 3, 5, 10, 15, 20, 30, 60, 120]

    private var isThreadsWatcher: Bool { watcher.kind == "assignedThreads" }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Configure Watcher")
                    .font(.title3.weight(.semibold))
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Done") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(watcher.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(16)
            Divider()
            Form {
                Section("Source") {
                    TextField("Name", text: $watcher.name, prompt: Text(isThreadsWatcher ? "Assigned Threads" : "USA Archery Email"))
                    Toggle("Enabled", isOn: $watcher.enabled)
                    Picker("Source", selection: $watcher.kind) {
                        Text("Agent Browser (Outlook / Gmail)").tag("agentBrowserEmail")
                        Text("Apple Mail (local index)").tag("appleMail")
                        Text("Assigned Threads (in Agent's scope)").tag("assignedThreads")
                    }
                    .onChange(of: watcher.kind) { oldKind, newKind in
                        if newKind == "assignedThreads", oldKind != "assignedThreads" {
                            if watcher.name.hasPrefix("Email Watcher") { watcher.name = "Assigned Threads" }
                            if watcher.intervalMinutes <= 5 { watcher.intervalMinutes = 30 }
                        } else if newKind != "assignedThreads", oldKind == "assignedThreads" {
                            if watcher.name.hasPrefix("Assigned Threads") { watcher.name = "Email Watcher" }
                            if watcher.intervalMinutes == 30 { watcher.intervalMinutes = 5 }
                        }
                    }
                    if watcher.kind == "agentBrowserEmail" {
                        HStack {
                            TextField("Inbox URL or site", text: $watcher.url, prompt: Text("https://outlook.cloud.microsoft/mail/inbox"))
                            Menu("Preset") {
                                Button("Outlook Web") { watcher.url = "https://outlook.cloud.microsoft/mail/inbox" }
                                Button("Gmail") { watcher.url = "https://mail.google.com/mail/u/0/#inbox" }
                                let saved = AgentBrowserClient.shared.savedSites
                                if !saved.isEmpty {
                                    Divider()
                                    ForEach(saved) { site in
                                        Button(site.name) { watcher.url = site.url }
                                    }
                                }
                            }
                            .fixedSize()
                        }
                        if AgentBrowserEmailScraper.sentURL(watcher.url) != nil {
                            Toggle("Watch Inbox and Sent Items", isOn: Binding(
                                get: { watcher.includeSent == true },
                                set: { if $0 { watcher.useOutlookSweep() } else { watcher.includeSent = false } }
                            ))
                            Text("Includes read mail and human replies in notifications. Starts with a 20-minute interval from 7 AM to 7 PM.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    } else if watcher.kind == "appleMail" {
                        TextField("Account domain", text: $watcher.account, prompt: Text("usarchery.org"))
                    } else if isThreadsWatcher {
                        Text("Batches compact diffs from settled or archived threads in this Agent's scope, ignoring turns triggered by this Agent itself.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Picker(isThreadsWatcher ? "When threads change" : "When new items arrive", selection: $watcher.mode) {
                        if isThreadsWatcher {
                            Text("Quiet sync · ask on follow-ups").tag("askInChat")
                            Text("Sync memory & Desk silently only").tag("quietTriage")
                        } else {
                            Text("Ask me in chat").tag("askInChat")
                            Text("Quiet triage to Desk").tag("quietTriage")
                        }
                    }
                }

                Section("Schedule") {
                    Picker("Check every", selection: $watcher.intervalMinutes) {
                        ForEach(Self.intervalChoices, id: \.self) { mins in
                            Text(mins == 1 ? "1 minute" : mins >= 60 && mins % 60 == 0 ? "\(mins / 60) hour\(mins == 60 ? "" : "s")" : "\(mins) minutes").tag(mins)
                        }
                    }
                    Toggle("Weekdays only", isOn: $watcher.weekdaysOnly)
                    Toggle("Restrict active hours", isOn: $useActiveHours)
                    if useActiveHours {
                        HStack {
                            Picker("From", selection: $startHour) {
                                ForEach(0..<24, id: \.self) { h in Text(Self.hourLabel(h)).tag(h) }
                            }
                            Picker("To", selection: $endHour) {
                                ForEach(0..<24, id: \.self) { h in Text(Self.hourLabel(h)).tag(h) }
                            }
                        }
                    }
                }

                Section(isThreadsWatcher ? "Filtering & Guidance" : "Smart Filtering") {
                    if isThreadsWatcher {
                        Toggle("Stay silent when nothing needs you", isOn: $watcher.smartFilter)
                        Text("Silently keeps memory and Desk cards synced without pinging you unless an external follow-up or cross-thread handoff comes up.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField("Ignore threads (titles)", text: $ignoreText, prompt: Text("Scratchpad, Test"))
                        TextField("Only watch keywords (optional)", text: $keywordsText, prompt: Text("final, export, proof, ClickUp"))
                    } else {
                        Toggle("Smart filter", isOn: $watcher.smartFilter)
                        Text("Skips newsletters, receipts, calendar auto-replies, and automated notifications before messaging you.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if watcher.includeSent != true || watcher.kind != "agentBrowserEmail" {
                            Toggle("Unread emails only", isOn: $watcher.unreadOnly)
                        }
                        TextField("Always flag (VIP senders)", text: $vipText, prompt: Text("samantha@usarchery.org, ryan@usarchery.org"))
                        TextField("Always ignore (senders / domains)", text: $ignoreText, prompt: Text("noreply@, newsletter@"))
                        TextField("Only include keywords (optional)", text: $keywordsText, prompt: Text("invoice, urgent, proof"))
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Custom filter instructions").font(.caption).foregroundStyle(.secondary)
                        TextEditor(text: $watcher.filterPrompt)
                            .font(.callout)
                            .frame(minHeight: 72)
                    }
                }
            }
            .formStyle(.grouped)
        }
        .frame(width: 500, height: 610)
        .onAppear {
            if let s = watcher.activeStartHour, let e = watcher.activeEndHour {
                useActiveHours = true
                startHour = s
                endHour = e
            }
            vipText = watcher.vipSenders.joined(separator: ", ")
            ignoreText = watcher.ignoreSenders.joined(separator: ", ")
            keywordsText = watcher.includeKeywords.joined(separator: ", ")
        }
    }

    private func save() {
        var out = watcher
        if useActiveHours {
            out.activeStartHour = startHour
            out.activeEndHour = endHour
        } else {
            out.activeStartHour = nil
            out.activeEndHour = nil
        }
        out.vipSenders = Self.parseCSV(vipText)
        out.ignoreSenders = Self.parseCSV(ignoreText)
        out.includeKeywords = Self.parseCSV(keywordsText)
        onSave(out)
        dismiss()
    }

    private static func parseCSV(_ raw: String) -> [String] {
        raw.split(whereSeparator: { $0 == "," || $0 == "\n" })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private static func hourLabel(_ hour: Int) -> String {
        if hour == 0 { return "12 AM" }
        if hour < 12 { return "\(hour) AM" }
        if hour == 12 { return "12 PM" }
        return "\(hour - 12) PM"
    }
}

/// Circular profile picture for a Desk Agent on Mac, falling back to its scope icon.
struct DeskAgentAvatar: View {
    let agent: Companion.DeskAgent
    var size: CGFloat = 32
    @State private var loadedImage: NSImage?

    private static let cache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = 64
        c.totalCostLimit = 16 * 1024 * 1024
        return c
    }()

    private var cacheKey: String? {
        guard let updatedAt = agent.avatarUpdatedAt else { return nil }
        return "\(agent.id.uuidString)-\(updatedAt.timeIntervalSince1970)"
    }

    private var iconName: String {
        if agent.effectiveScopes.count > 1 { return "square.stack" }
        switch agent.scopeKind {
        case "hub": return "atom"
        case "studio": return "paintpalette"
        case "project": return "folder"
        default: return "tray"
        }
    }

    private var displayImage: NSImage? {
        guard let key = cacheKey else { return nil }
        return Self.cache.object(forKey: key as NSString) ?? loadedImage
    }

    nonisolated private static func decodeDownsampled(_ data: Data, maxPixels: Int = 192) -> NSImage? {
        if let source = CGImageSourceCreateWithData(data as CFData, nil),
           let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, [
               kCGImageSourceCreateThumbnailFromImageAlways: true,
               kCGImageSourceCreateThumbnailWithTransform: true,
               kCGImageSourceThumbnailMaxPixelSize: maxPixels,
           ] as CFDictionary) {
            return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        }
        return NSImage(data: data)
    }

    var body: some View {
        ZStack {
            if let image = displayImage {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                Circle()
                    .fill((agent.enabled ? Color.accentColor : Color.secondary).opacity(0.14))
                Image(systemName: iconName)
                    .font(.system(size: size * 0.44, weight: .semibold))
                    .foregroundStyle(agent.enabled ? Color.accentColor : Color.secondary)
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .overlay(Circle().strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.75))
        .task(id: cacheKey) {
            guard let key = cacheKey else { loadedImage = nil; return }
            if let cached = Self.cache.object(forKey: key as NSString) {
                loadedImage = cached
                return
            }
            let agentID = agent.id
            let decoded = await Task.detached(priority: .utility) { () -> NSImage? in
                guard let data = DeskMemory.forAgent(agentID).readAvatar() else { return nil }
                return Self.decodeDownsampled(data)
            }.value
            guard !Task.isCancelled else { return }
            if let decoded {
                let cost = max(1, Int(decoded.size.width * decoded.size.height * 4))
                Self.cache.setObject(decoded, forKey: key as NSString, cost: cost)
            }
            loadedImage = decoded
        }
    }
}


/// Top-level Mac sidebar for scoped Agents, kept separate from Projects, Studios, and Chats.
/// Selecting an Agent opens its live conversation in the main detail pane beside this list.
struct AgentsSidebar: View {
    @Environment(AppModel.self) private var model
    @AppStorage("macActivitySidebarCards") private var activityCards = true
    let search: String
    let menu: (ChatSession) -> AnyView

    @State private var adding = false
    @State private var editing: Companion.DeskAgent?
    @State private var viewingMemoryFor: Companion.DeskAgent?
    @State private var managingAutomationsFor: Companion.DeskAgent?
    @State private var migrating = false

    private var desk: DeskModel { .shared }

    private var knownPlaces: [Companion.DeskPlace] {
        if !desk.places.isEmpty { return desk.places }
        let hubs = model.activeHubs.map { Companion.DeskPlace(kind: "hub", id: $0.id, name: $0.name, detail: $0.summary) }
        let projects = model.sidebarProjects.map { Companion.DeskPlace(kind: "project", id: $0.id, name: $0.projectName, detail: $0.record.brief) }
        return hubs + projects
    }

    private var canMigrateLegacyUSAA: Bool {
        desk.agents.isEmpty && (try? ProjectAutomations.deskSourceRoutine(in: ProjectAutomations.load())) != nil
    }

    private var needle: String { search.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func childSessions(for agent: Companion.DeskAgent) -> [ChatSession] {
        var seen = Set<UUID>([agent.sessionID])
        var kids: [ChatSession] = []
        for session in model.activeSessions where session.id != agent.sessionID && session.record.workOf == nil {
            let belongs = session.record.sidechatOf == agent.sessionID
                || session.record.sidequestOf == agent.sessionID
                || session.record.agentID == agent.id
            guard belongs, seen.insert(session.id).inserted else { continue }
            kids.append(session)
        }
        return kids.sorted { a, b in
            if a.isWaitingOnYou != b.isWaitingOnYou { return a.isWaitingOnYou }
            if a.isRunning != b.isRunning { return a.isRunning }
            return a.lastActivity > b.lastActivity
        }
    }

    private var visibleAgents: [Companion.DeskAgent] {
        guard !needle.isEmpty else { return desk.agents }
        return desk.agents.filter { agent in
            let sessionTitle = model.sessions.first(where: { $0.id == agent.sessionID })?.title ?? ""
            let childMatch = childSessions(for: agent).contains { $0.title.localizedCaseInsensitiveContains(needle) }
            return agent.name.localizedCaseInsensitiveContains(needle)
                || agent.allScopesLabel.localizedCaseInsensitiveContains(needle)
                || (agent.lastSummary?.localizedCaseInsensitiveContains(needle) ?? false)
                || sessionTitle.localizedCaseInsensitiveContains(needle)
                || childMatch
        }
    }

    /// Fallback for Agent sessions present in AppModel before the Desk snapshot has loaded (or in unit tests).
    private var unlistedSessions: [ChatSession] {
        let knownSessionIDs = Set(desk.agents.map(\.sessionID))
        let knownAgentIDs = Set(desk.agents.map(\.id))
        return model.sidebarAgents.filter { session in
            guard !knownSessionIDs.contains(session.id) else { return false }
            if let aid = session.record.agentID, knownAgentIDs.contains(aid) { return false }
            if let parent = session.record.sidechatOf ?? session.record.workOf ?? session.record.sidequestOf,
               knownSessionIDs.contains(parent) { return false }
            guard !needle.isEmpty else { return true }
            return session.title.localizedCaseInsensitiveContains(needle)
        }
    }

    private var scopeColors: [String: Color] {
        DeskScopeColor.assign(desk.agents.map(\.primaryScopeColorKey))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Text("Agents")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityAddTraits(.isHeader)
                let total = desk.agents.count + unlistedSessions.count
                if total > 0 {
                    Text("\(total)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
                if desk.usesStudioDesk {
                    ComputerIcon(Flavor.otherComputer)
                }
                Spacer()
                Button { adding = true } label: { Image(systemName: "plus") }
                    .buttonStyle(.borderless)
                    .help("New Agent")
                    .accessibilityLabel("New Agent")
                    .accessibilityIdentifier("agents-sidebar-add")
            }
            .padding(.horizontal, 14)
            .frame(height: 26)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    if desk.studioOffline {
                        HStack(spacing: 6) {
                            Image(systemName: "wifi.slash").foregroundStyle(.secondary)
                            Text("\(Flavor.otherComputer) offline · Last known Agents")
                                .font(.caption).foregroundStyle(.secondary)
                            Spacer(minLength: 4)
                            Button("Retry") { desk.refresh() }
                                .buttonStyle(.link)
                                .font(.caption)
                        }
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.05)))
                    }
                    if canMigrateLegacyUSAA {
                        migrationBanner
                    }

                    if visibleAgents.isEmpty && unlistedSessions.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(needle.isEmpty ? "No Agents yet" : "No matching Agents")
                                .font(.callout.weight(.medium))
                                .foregroundStyle(.secondary)
                            if needle.isEmpty {
                                Text("Create a scoped Agent for a Studio, a project, or General work. Each keeps its own chat, memory, and automations.")
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                                Button { adding = true } label: { Label("New Agent", systemImage: "plus") }
                                    .controlSize(.small)
                                    .padding(.top, 2)
                            }
                        }
                        .padding(12)
                    } else {
                        ForEach(visibleAgents) { agent in
                            agentCard(agent)
                        }
                        ForEach(unlistedSessions) { session in
                            fallbackSessionRow(session)
                        }
                    }

                    // What's active and new, then pinned threads (Shelby, 2026-12-09), with the
                    // same cards and menus as Activity.
                    Divider().opacity(0.45).padding(.vertical, 6)
                    ActivitySidebar(search: search, cards: activityCards, underAgents: true, hideDockedChatterbox: true, menu: menu)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
            }
            .accessibilityLabel("Agents")
            .accessibilityIdentifier("agents-sidebar")
        }
        .environment(\.deskScopeColors, scopeColors)
        .onAppear {
            desk.appeared()
            Task { await desk.loadPlaces() }
        }
        .task {
            if SkillCatalogModel.shared.entries.isEmpty {
                SkillCatalogModel.shared.reload()
            }
        }
        .onDisappear { desk.disappeared() }
        .sheet(isPresented: $adding) {
            DeskAgentEditorSheet(existing: nil, initialPlace: nil, places: knownPlaces, desk: desk)
                .environment(model)
        }
        .sheet(item: $editing) { agent in
            DeskAgentEditorSheet(existing: agent, initialPlace: nil, places: knownPlaces, desk: desk)
                .environment(model)
        }
        .sheet(item: $managingAutomationsFor) { agent in
            AutomationsSheet(projectFolder: nil, projectName: agent.name, agent: agent)
                .environment(model)
        }
        .sheet(item: $viewingMemoryFor) { agent in
            DeskAgentMemorySheet(agent: agent, desk: desk)
        }
    }

    private var migrationBanner: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "sparkles").foregroundStyle(Color.accentColor)
                Text("Migrate USAA Updates").font(.callout.weight(.semibold))
            }
            Text("Move your existing Desk source routine and memory into a scoped USA Archery Agent.")
                .font(.caption).foregroundStyle(.secondary)
            Button(migrating ? "Migrating…" : "Migrate") {
                migrating = true
                Task {
                    _ = await desk.migrateUSAAUpdates()
                    migrating = false
                }
            }
            .disabled(migrating)
            .controlSize(.small)
            .buttonStyle(.borderedProminent)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.accentColor.opacity(0.10)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.accentColor.opacity(0.28), lineWidth: 1))
    }

    private func agentCard(_ agent: Companion.DeskAgent) -> some View {
        let session = model.sessions.first(where: { $0.id == agent.sessionID })
        let selected = model.selectedID == agent.sessionID
            || (StudioClient.shared.active && StudioClient.shared.selected == agent.sessionID)
        let running = agent.isRunning == true || desk.runningAgents.contains(agent.id) || session?.isRunning == true
        let waiting = session?.isWaitingOnYou == true
        let unread = Attention.shared.unread.contains(agent.sessionID) && !running

        let children = childSessions(for: agent)
        return VStack(alignment: .leading, spacing: 2) {
            DeskAgentCardRow(
                agent: agent,
                session: session,
                desk: desk,
                selected: selected,
                running: running,
                waiting: waiting,
                unread: unread,
                onOpen: {
                    desk.open(agent.sessionID, in: model)
                },
                onRunSkill: { skillID in Task { await desk.runAgent(agent.id, skillID: skillID) } },
                onMemory: { viewingMemoryFor = agent },
                onAutomations: { managingAutomationsFor = agent },
                onEdit: { editing = agent }
            )
            .contextMenu {
                quickSkillMenu(for: agent)
                Divider()
                Button("Memory\u{2026}") { viewingMemoryFor = agent }
                Button("Automations\u{2026}") { managingAutomationsFor = agent }
                Button("Edit Agent\u{2026}") { editing = agent }
                if let session {
                    Divider()
                    menu(session)
                }
            }
            ForEach(children) { child in
                let childSelected = model.selectedID == child.id
                SidebarRow(session: child, shortcut: nil, compact: true)
                    .padding(.vertical, 3)
                    .padding(.leading, 24)
                    .padding(.trailing, 8)
                    .overlay(alignment: .leading) {
                        Image(systemName: child.record.workOf != nil ? "arrow.turn.down.right"
                              : child.isSidequest ? "point.topleft.down.to.point.bottomright.curvepath"
                              : "bubble.left.and.bubble.right")
                            .font(.system(size: 9, weight: .semibold)).foregroundStyle(.tertiary)
                            .padding(.leading, 8)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(childSelected ? SessionMarks.selectedFill : Color.primary.opacity(0.03))
                            .needsYouBar(child.isWaitingOnYou)
                    )
                    .contentShape(Rectangle())
                    .onTapGesture {
                        Attention.shared.markSeen(child.id)
                        model.selectedID = child.id
                    }
                    .contextMenu { menu(child) }
                    .padding(.leading, 8)
            }
        }
        .accessibilityIdentifier("agent-sidebar-\(agent.id.uuidString)")
    }

    @ViewBuilder
    private func quickSkillMenu(for agent: Companion.DeskAgent) -> some View {
        let entries = SkillCatalogModel.shared.entries
        let categories = SkillCatalogModel.shared.categories
        Menu {
            Button {
                Task { await desk.updateAgent(agent.id, .init(quickSkillID: "")) }
            } label: {
                if agent.quickSkillID == nil {
                    Label("None (hide button)", systemImage: "checkmark")
                } else {
                    Text("None (hide button)")
                }
            }
            if !entries.isEmpty {
                Divider()
                if entries.count > 12, !categories.isEmpty {
                    ForEach(categories, id: \.self) { category in
                        let inCat = SkillCatalog.entries(inCategory: category, from: entries)
                        if !inCat.isEmpty {
                            Menu(category) {
                                ForEach(inCat) { entry in
                                    quickSkillMenuItem(entry, agent: agent)
                                }
                            }
                        }
                    }
                    let uncategorized = entries.filter(\.categories.isEmpty)
                    if !uncategorized.isEmpty {
                        Menu("Other") {
                            ForEach(uncategorized) { entry in
                                quickSkillMenuItem(entry, agent: agent)
                            }
                        }
                    }
                } else {
                    ForEach(entries) { entry in
                        quickSkillMenuItem(entry, agent: agent)
                    }
                }
            } else {
                Divider()
                Text("Add skills in Settings \u{2192} Skills")
            }
        } label: {
            Label(
                agent.quickSkillName.map { "Quick Skill (\($0))" } ?? "Assign Quick Skill",
                systemImage: "wand.and.stars"
            )
        }
    }

    @ViewBuilder
    private func quickSkillMenuItem(_ entry: SkillEntry, agent: Companion.DeskAgent) -> some View {
        Button {
            Task { await desk.updateAgent(agent.id, .init(quickSkillID: entry.id)) }
        } label: {
            if agent.quickSkillID == entry.id {
                Label(entry.name, systemImage: "checkmark")
            } else {
                Text(entry.name)
            }
        }
    }

    private func fallbackSessionRow(_ session: ChatSession) -> some View {
        let selected = model.selectedID == session.id
        return SidebarRow(session: session, shortcut: nil, compact: false, parentTags: [])
            .padding(.vertical, 6)
            .padding(.horizontal, 8)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(selected ? SessionMarks.selectedFill : Color.primary.opacity(0.045))
                    .needsYouBar(session.isWaitingOnYou)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(selected ? Color.accentColor.opacity(0.45) : Color.primary.opacity(0.09), lineWidth: 1)
            )
            .contentShape(Rectangle())
            .onTapGesture { model.selectedID = session.id }
            .contextMenu { menu(session) }
    }
}

/// Compact one-row Agent card for the Mac Agents sidebar: avatar + name/scope on the left,
/// hover-revealed tool icons (Memory, Automations, Settings) and an interactive status chip on the right.
struct DeskAgentCardRow: View {
    @Environment(\.deskScopeColors) private var scopeColors
    let agent: Companion.DeskAgent
    let session: ChatSession?
    let desk: DeskModel
    let selected: Bool
    let running: Bool
    let waiting: Bool
    let unread: Bool
    let onOpen: () -> Void
    let onRunSkill: (String) -> Void
    let onMemory: () -> Void
    let onAutomations: () -> Void
    let onEdit: () -> Void

    @State private var hovered = false

    private var scopeTint: Color {
        DeskScopeColor.color(agent.primaryScopeColorKey, in: scopeColors)
    }

    private var scopeSubtitle: String? {
        let trimmed = agent.displayScopeLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.caseInsensitiveCompare(agent.name) != .orderedSame { return trimmed }
        return agent.isGeneralScope ? nil : agent.scopeKind.capitalized
    }

    private var lastCheckedAt: Date? {
        let watcherLatest = (agent.watchers ?? []).compactMap(\.lastCheckedAt).max()
        switch (agent.lastCheckedAt, watcherLatest) {
        case let (a?, b?): return max(a, b)
        case let (a?, nil): return a
        case let (nil, b?): return b
        case (nil, nil): return nil
        }
    }

    private var inlineFinding: String? {
        if !agent.enabled { return "Paused" }
        if let problem = (agent.watchers ?? []).first(where: { $0.enabled && !($0.lastProblem ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })?.lastProblem {
            return problem.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if waiting {
            if let waitingItem = desk.snapshot?.needsYou.first(where: { $0.chatID == agent.sessionID }) {
                let text = waitingItem.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { return text }
            }
            if let pending = session?.pendingRequests.last {
                switch pending.kind {
                case .questions: return "Question"
                case .approval: return pending.approvalStyle == .plan ? "Plan ready" : pending.approvalStyle == .scope ? "Scope request" : "Permission"
                default: break
                }
            }
        }
        return nil
    }

    var body: some View {
        let finding = inlineFinding
        HStack(spacing: 10) {
            ZStack(alignment: .bottomTrailing) {
                DeskAgentAvatar(agent: agent, size: 38)
                if waiting || unread {
                    Circle()
                        .fill(waiting ? Color.attention : Color.accentColor)
                        .frame(width: 10, height: 10)
                        .overlay(Circle().stroke(Color(nsColor: .windowBackgroundColor), lineWidth: 2))
                        .offset(x: 1, y: 1)
                }
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(agent.name)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                if scopeSubtitle != nil || finding != nil {
                    HStack(spacing: 4) {
                        if let scope = scopeSubtitle {
                            Text(scope)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(scopeTint)
                                .lineLimit(1)
                        }
                        if let finding {
                            if scopeSubtitle != nil {
                                Text("\u{00B7}")
                                    .font(.caption)
                                    .foregroundStyle(Color.metadata)
                            }
                            Text(finding)
                                .font(.caption.weight(agent.enabled ? .regular : .medium))
                                .foregroundStyle(!agent.enabled ? Color.orange : Color.metadata)
                                .lineLimit(1)
                        }
                    }
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 6) {
                if hovered {
                    HStack(spacing: 5) {
                        Button(action: onMemory) {
                            Image(systemName: "brain")
                                .font(.caption)
                                .frame(width: 18, height: 18)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(Color.metadata)
                        .help("View and edit \(agent.name) memory files")
                        .accessibilityLabel("Memory")
                        .accessibilityIdentifier("agent-memory-\(agent.id.uuidString)")

                        Button(action: onAutomations) {
                            Image(systemName: "clock.arrow.circlepath")
                                .font(.caption)
                                .frame(width: 18, height: 18)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(Color.metadata)
                        .help("Manage automations for \(agent.name)")
                        .accessibilityLabel("Automations")

                        Button(action: onEdit) {
                            Image(systemName: "slider.horizontal.3")
                                .font(.caption)
                                .frame(width: 18, height: 18)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(Color.metadata)
                        .help("Edit \(agent.name) settings and instructions")
                        .accessibilityLabel("Edit \(agent.name)")
                    }
                    .transition(.opacity)
                }

                statusChip
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(selected ? SessionMarks.selectedFill : Color.primary.opacity(hovered ? 0.065 : 0.045))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(
                    waiting ? Color.attention.opacity(0.65)
                        : selected ? Color.accentColor.opacity(0.45)
                        : Color.primary.opacity(hovered ? 0.16 : 0.09),
                    lineWidth: 1
                )
        )
        .contentShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
        .onTapGesture(perform: onOpen)
        .onHover { inside in
            withAnimation(.easeOut(duration: 0.14)) { hovered = inside }
        }
    }

    @ViewBuilder
    private var statusChip: some View {
        if waiting {
            Button(action: onOpen) {
                Text("Needs you")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(Color.attention)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(Color.attention.opacity(0.16)))
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .fixedSize()
            .help("Open \(agent.name) — needs your attention")
            .accessibilityLabel("\(agent.name) needs you")
            .accessibilityIdentifier("agent-status-\(agent.id.uuidString)")
        } else if running {
            HStack(spacing: 4) {
                Text("Working\u{2026}")
                ActivitySpinner(color: .blue).frame(width: 9, height: 9)
            }
            .font(.caption2.weight(.medium))
            .foregroundStyle(Color.blue)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Capsule().fill(Color.blue.opacity(0.16)))
            .fixedSize()
            .help("\(agent.name) is working")
            .accessibilityLabel("\(agent.name) is working")
            .accessibilityIdentifier("agent-status-\(agent.id.uuidString)")
        } else if let skillID = agent.quickSkillID, !skillID.isEmpty {
            let label = agent.quickSkillName ?? SkillCatalog.humanizeSlug(skillID)
            Button {
                onRunSkill(skillID)
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "wand.and.stars")
                        .font(.system(size: 9.5, weight: .semibold))
                    Text(label)
                        .lineLimit(1)
                }
                .font(.caption2.weight(.medium))
                .foregroundStyle(hovered ? Color.primary : Color.metadata)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Capsule().fill(Color.primary.opacity(hovered ? 0.12 : 0.07)))
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .fixedSize()
            .help("Run \u{201C}\(label)\u{201D} with \(agent.name) (right-click card to change or hide)")
            .accessibilityLabel("Run \(label) with \(agent.name)")
            .accessibilityIdentifier("agent-status-\(agent.id.uuidString)")
        }
    }
}

/// Viewer and editor for an Agent's memory folder (`projects.md`, `instructions.md`, `index.md`, `reported.md`, and notes).
struct DeskAgentMemorySheet: View {
    @Environment(\.dismiss) private var dismiss
    let agent: Companion.DeskAgent
    let desk: DeskModel

    @State private var memory: Companion.DeskAgentMemory?
    @State private var selectedPath: String?
    @State private var editing = false
    @State private var draft = ""
    @State private var loading = false
    @State private var saving = false

    private var selectedFile: Companion.DeskAgentMemoryFile? {
        guard let files = memory?.files else { return nil }
        if let selectedPath, let match = files.first(where: { $0.path == selectedPath }) { return match }
        return files.first
    }

    private func label(for path: String) -> String {
        switch path {
        case "projects.md": "Projects"
        case "instructions.md": "Instructions"
        case "index.md": "Index"
        case "reported.md": "Reported"
        default: path
        }
    }

    private func icon(for path: String) -> String {
        switch path {
        case "projects.md": "list.bullet.rectangle"
        case "instructions.md": "doc.text"
        case "index.md": "book.pages"
        case "reported.md": "clock.arrow.circlepath"
        default: "note.text"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "brain").font(.title3).foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(agent.name) Memory").font(.title3.weight(.semibold))
                    Text(agent.allScopesLabel).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button { Task { await reload() } } label: { Image(systemName: "arrow.clockwise") }
                    .disabled(loading)
                    .help("Reload memory files")
                if let dir = memory?.directory {
                    Button("Reveal in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: dir)])
                    }
                }
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(16)
            Divider()

            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 4) {
                    if let files = memory?.files, !files.isEmpty {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 3) {
                                ForEach(files) { file in
                                    let isSelected = file.path == selectedFile?.path
                                    Button {
                                        selectedPath = file.path
                                        editing = false
                                        draft = file.content
                                    } label: {
                                        HStack(spacing: 8) {
                                            Image(systemName: icon(for: file.path))
                                                .font(.caption)
                                                .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                                                .frame(width: 16)
                                            VStack(alignment: .leading, spacing: 1) {
                                                Text(label(for: file.path))
                                                    .font(.callout.weight(isSelected ? .semibold : .regular))
                                                    .lineLimit(1)
                                                if label(for: file.path) != file.path {
                                                    Text(file.path).font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
                                                }
                                            }
                                            Spacer(minLength: 0)
                                        }
                                        .padding(.horizontal, 10).padding(.vertical, 7)
                                        .background(RoundedRectangle(cornerRadius: 8).fill(isSelected ? Color.accentColor.opacity(0.14) : Color.clear))
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(10)
                        }
                    } else if loading {
                        ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        Text("No memory files yet").font(.caption).foregroundStyle(.secondary).padding(14)
                        Spacer()
                    }
                }
                .frame(width: 200)
                .background(Color.primary.opacity(0.025))

                Divider()

                VStack(alignment: .leading, spacing: 0) {
                    if let file = selectedFile {
                        HStack(spacing: 8) {
                            Text(file.path).font(.headline.monospaced())
                            if let updated = file.updatedAt {
                                Text("Updated \(DeskText.ago(updated))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if editing {
                                Button("Cancel") {
                                    draft = file.content
                                    editing = false
                                }
                                Button(saving ? "Saving…" : "Save") { save(file.path) }
                                    .buttonStyle(.borderedProminent)
                                    .disabled(saving)
                                    .keyboardShortcut("s", modifiers: .command)
                            } else {
                                Button("Edit") {
                                    draft = file.content
                                    editing = true
                                }
                            }
                        }
                        .padding(.horizontal, 16).padding(.vertical, 10)
                        Divider()

                        if editing {
                            TextEditor(text: $draft)
                                .font(.system(.body, design: .monospaced))
                                .padding(12)
                        } else {
                            ScrollView {
                                let trimmed = file.content.trimmingCharacters(in: .whitespacesAndNewlines)
                                if trimmed.isEmpty {
                                    Text("Empty file").font(.callout).foregroundStyle(.secondary)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(16)
                                } else {
                                    MarkdownText(text: file.content)
                                        .textSelection(.enabled)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(16)
                                }
                            }
                        }
                    } else if loading {
                        ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        ContentUnavailableView("No Memory File Selected", systemImage: "brain")
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(width: 760, height: 540)
        .task { await reload() }
    }

    private func reload() async {
        loading = true
        defer { loading = false }
        if let loaded = await desk.agentMemory(agent.id, name: agent.name, scopeLabel: agent.scopeLabel) {
            memory = loaded
            if selectedPath == nil || !loaded.files.contains(where: { $0.path == selectedPath }) {
                selectedPath = loaded.files.first?.path
            }
            if !editing, let current = selectedFile { draft = current.content }
        }
    }

    private func save(_ path: String) {
        saving = true
        Task {
            defer { saving = false }
            if let updated = await desk.writeAgentMemory(agent.id, path: path, content: draft, name: agent.name, scopeLabel: agent.scopeLabel) {
                memory = updated
                editing = false
            }
        }
    }
}

/// The session a Desk card's task runs in, as its own card (Shelby, 2026-12-08): the sidebar's
/// card (icon, agent, title, time, queue and spinner); a click runs `open`.
struct DeskSessionCard: View {
    let session: ChatSession
    let open: () -> Void
    var body: some View {
        ThreadCard(session: session, open: open)
            .accessibilityIdentifier("desk-session-card")
    }
}
