import ImageIO
import PhotosUI
import SwiftUI

struct MobileAgentEditorSheet: View {
    @Environment(MobileStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let existing: Companion.Agent?
    let initialScope: Companion.AgentScope?
    let onError: (String) -> Void

    @State private var name = ""
    @State private var isGeneral = true
    @State private var selectedScopes: [Companion.AgentScope] = []
    @State private var backend = ""
    @State private var instructions = ""
    @State private var enabled = true
    @State private var watchers: [Companion.AgentWatcher] = []
    @State private var editingWatcher: Companion.AgentWatcher?
    @State private var saving = false
    @State private var avatarPick: PhotosPickerItem?
    @State private var avatarImage: UIImage?
    @State private var pendingAvatarData: Data?
    @State private var pendingRemoveAvatar = false

    private var studioScopes: [Companion.AgentScope] {
        var result: [Companion.AgentScope] = []
        var seenIDs = Set<String>()
        for hub in store.hubList?.hubs ?? [] where !hub.isPlaybookView {
            let sid = hub.id.uuidString
            guard seenIDs.insert(sid.lowercased()).inserted else { continue }
            result.append(Companion.AgentScope(kind: "studio", scopeID: sid, label: hub.name))
        }
        for group in store.chatList?.groups ?? [] where group.kind == .studio {
            guard let id = group.hubID ?? group.studioID else { continue }
            let sid = id.uuidString
            guard seenIDs.insert(sid.lowercased()).inserted else { continue }
            result.append(Companion.AgentScope(kind: "studio", scopeID: sid, label: group.title))
        }
        return result.sorted { $0.label.localizedCaseInsensitiveCompare($1.label) == .orderedAscending }
    }

    private var projectScopes: [Companion.AgentScope] {
        var seen = Set<String>()
        var result: [Companion.AgentScope] = []
        for group in store.chatList?.groups ?? [] where group.kind == .projects {
            for chat in group.chats {
                let label = (chat.project ?? chat.title).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !label.isEmpty, seen.insert(label.lowercased()).inserted else { continue }
                result.append(Companion.AgentScope(kind: "project", scopeID: nil, label: label))
            }
        }
        return result.sorted { $0.label.localizedCaseInsensitiveCompare($1.label) == .orderedAscending }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Profile Picture") {
                    HStack(spacing: 14) {
                        ZStack {
                            if let avatarImage {
                                Image(uiImage: avatarImage)
                                    .resizable()
                                    .aspectRatio(contentMode: .fill)
                            } else {
                                Circle().fill(Color.accentColor.opacity(0.14))
                                Image(systemName: "person.crop.circle")
                                    .font(.system(size: 26))
                                    .foregroundStyle(Color.accentColor)
                            }
                        }
                        .frame(width: 56, height: 56)
                        .clipShape(Circle())
                        .overlay(Circle().strokeBorder(Color.primary.opacity(0.14), lineWidth: 1))

                        HStack(spacing: 10) {
                            PhotosPicker(selection: $avatarPick, matching: .images) {
                                Text(avatarImage == nil ? "Choose Photo" : "Change Photo")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)

                            if avatarImage != nil {
                                Button("Remove", role: .destructive) {
                                    avatarImage = nil
                                    pendingAvatarData = nil
                                    pendingRemoveAvatar = true
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }
                    }
                    .padding(.vertical, 2)
                }
                Section("Identity") {
                    TextField("Agent name", text: $name)
                    Picker("Model", selection: $backend) {
                        Text("Default").tag("")
                        Text("Claude").tag("claude")
                        Text("Codex").tag("codex")
                        Text("Gemini").tag("gemini")
                    }
                    if existing != nil {
                        Toggle("Enabled", isOn: $enabled)
                    }
                }
                Section {
                    Toggle("General (all hubs & projects)", isOn: $isGeneral)
                    if !isGeneral {
                        if !studioScopes.isEmpty {
                            ForEach(studioScopes, id: \.self) { scope in
                                mobileScopeRow(scope: scope, icon: "paintpalette")
                            }
                        }
                        if !projectScopes.isEmpty {
                            ForEach(projectScopes, id: \.self) { scope in
                                mobileScopeRow(scope: scope, icon: "folder")
                            }
                        }
                    }
                } header: {
                    Text("Scopes")
                } footer: {
                    if !isGeneral {
                        if selectedScopes.isEmpty {
                            Text("Select at least one Hub or Project, or turn on General.")
                                .foregroundStyle(.orange)
                        } else if selectedScopes.count == 1 {
                            Text("Covers threads, watchers, and tools for \(selectedScopes[0].label).")
                        } else {
                            Text("\(selectedScopes.count) scopes selected · Primary: \(selectedScopes[0].label). Tap the star to change primary.")
                        }
                    }
                }
                Section("Watchers") {
                    if watchers.isEmpty {
                        Text("No watchers yet. Add an Email or Assigned Threads watcher so this Agent stays in sync and asks you when something needs your call.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach($watchers) { $watcher in
                            HStack(spacing: 10) {
                                Toggle("", isOn: $watcher.enabled)
                                    .labelsHidden()
                                Button {
                                    editingWatcher = watcher
                                } label: {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(watcher.name)
                                            .font(.subheadline.weight(.medium))
                                            .foregroundStyle(.primary)
                                        Text(watcher.summaryLine)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                        if let problem = watcher.lastProblem, !problem.isEmpty {
                                            Text(problem)
                                                .font(.caption2)
                                                .foregroundStyle(.orange)
                                                .lineLimit(2)
                                        }
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .buttonStyle(.plain)
                                if let existing {
                                    Button("Check") {
                                        let wid = watcher.id
                                        Task { @MainActor in
                                            do { _ = try await store.checkAgentWatchers(existing.id, watcherID: wid) }
                                            catch { onError(error.localizedDescription) }
                                        }
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.mini)
                                }
                            }
                            .swipeActions(edge: .trailing) {
                                Button(role: .destructive) {
                                    let wid = watcher.id
                                    watchers.removeAll { $0.id == wid }
                                } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                            }
                        }
                    }
                    Menu {
                        Button {
                            let fresh = Companion.AgentWatcher.defaultOutlookEmail(
                                name: watchers.contains { $0.kind != "assignedThreads" } ? "Email Watcher \(watchers.count + 1)" : "Email Watcher"
                            )
                            watchers.append(fresh)
                            editingWatcher = fresh
                        } label: {
                            Label("Email Watcher", systemImage: "envelope")
                        }
                        Button {
                            let fresh = Companion.AgentWatcher.defaultAssignedThreads(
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
                }
                Section("Standing Instructions") {
                    TextEditor(text: $instructions)
                        .frame(minHeight: 120)
                }
                if let existing {
                    Section {
                        Button("Remove Agent", role: .destructive) {
                            Task { @MainActor in
                                do { _ = try await store.deleteAgent(existing.id); dismiss() }
                                catch { onError(error.localizedDescription) }
                            }
                        }
                    }
                }
            }
            .navigationTitle(existing == nil ? "New Agent" : "Edit Agent")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(saving ? "Saving…" : "Save") { save() }
                        .disabled(saving || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || (!isGeneral && selectedScopes.isEmpty))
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
                } else if let initialScope {
                    name = "\(initialScope.label) Agent"
                    isGeneral = false
                    selectedScopes = [initialScope]
                }
            }
            .task(id: existing?.avatarUpdatedAt) {
                guard let existing, avatarImage == nil, !pendingRemoveAvatar else { return }
                avatarImage = await store.agentAvatar(existing.id, updatedAt: existing.avatarUpdatedAt)
            }
            .onChange(of: avatarPick) { _, item in
                guard let item else { return }
                Task { @MainActor in
                    defer { avatarPick = nil }
                    guard let raw = try? await item.loadTransferable(type: Data.self) else { return }
                    let prepared: (UIImage, Data)? = await Task.detached(priority: .userInitiated) {
                        let image: UIImage?
                        if let source = CGImageSourceCreateWithData(raw as CFData, nil),
                           let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                               kCGImageSourceCreateThumbnailFromImageAlways: true,
                               kCGImageSourceCreateThumbnailWithTransform: true,
                               kCGImageSourceThumbnailMaxPixelSize: 512,
                           ] as CFDictionary) {
                            image = UIImage(cgImage: cg)
                        } else {
                            image = UIImage(data: raw)
                        }
                        guard let image,
                              let encoded = image.jpegData(compressionQuality: 0.9) ?? image.pngData() else { return nil }
                        return (image, encoded)
                    }.value
                    guard let (image, encoded) = prepared else { return }
                    avatarImage = image
                    pendingAvatarData = encoded
                    pendingRemoveAvatar = false
                }
            }
            .sheet(item: $editingWatcher) { draft in
                MobileAgentWatcherEditorSheet(watcher: draft) { updated in
                    if let idx = watchers.firstIndex(where: { $0.id == updated.id }) {
                        watchers[idx] = updated
                    } else {
                        watchers.append(updated)
                    }
                }
            }
        }
    }

    private func matchesScope(_ a: Companion.AgentScope, _ b: Companion.AgentScope) -> Bool {
        guard a.kind == b.kind else { return false }
        if let aid = a.scopeID, let bid = b.scopeID {
            return aid.caseInsensitiveCompare(bid) == .orderedSame
        }
        return a.label.caseInsensitiveCompare(b.label) == .orderedSame
    }

    private func isScopeSelected(_ scope: Companion.AgentScope) -> Bool {
        selectedScopes.contains { matchesScope($0, scope) }
    }

    private func toggleScope(_ scope: Companion.AgentScope) {
        if isScopeSelected(scope) {
            selectedScopes.removeAll { matchesScope($0, scope) }
        } else {
            selectedScopes.append(scope)
        }
    }

    private func makePrimary(_ scope: Companion.AgentScope) {
        guard let idx = selectedScopes.firstIndex(where: { matchesScope($0, scope) }), idx > 0 else { return }
        let item = selectedScopes.remove(at: idx)
        selectedScopes.insert(item, at: 0)
    }

    @ViewBuilder
    private func mobileScopeRow(scope: Companion.AgentScope, icon: String) -> some View {
        let checked = isScopeSelected(scope)
        let isPrimary = checked && selectedScopes.count > 1 && selectedScopes.first.map { matchesScope($0, scope) } == true
        HStack(spacing: 10) {
            Button {
                toggleScope(scope)
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(checked ? Color.accentColor : Color.secondary)
                    Image(systemName: icon)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(scope.label)
                        .foregroundStyle(.primary)
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if isPrimary {
                Text("Primary")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.accentColor.opacity(0.14)))
            } else if checked && selectedScopes.count > 1 {
                Button {
                    makePrimary(scope)
                } label: {
                    Image(systemName: "star")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Make \(scope.label) primary")
            }
        }
    }

    private func save() {
        saving = true
        let scopesToSave: [Companion.AgentScope] = isGeneral ? [] : selectedScopes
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
        Task { @MainActor in
            defer { saving = false }
            do {
                let targetID: UUID?
                if let existing {
                    _ = try await store.updateAgent(existing.id, .init(
                        name: name, scopeKind: kind, scopeID: scopeID, scopeLabel: label,
                        scopes: scopesToSave,
                        backend: backend, enabled: enabled, instructions: instructions, watchers: watchers
                    ))
                    targetID = existing.id
                } else {
                    let beforeIDs = Set((store.latestAgents?.agents ?? []).map(\.id))
                    let updated = try await store.createAgent(.init(
                        name: name, scopeKind: kind, scopeID: scopeID, scopeLabel: label,
                        scopes: scopesToSave,
                        backend: backend.isEmpty ? nil : backend,
                        instructions: instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : instructions,
                        watchers: watchers.isEmpty ? nil : watchers
                    ))
                    targetID = updated.agents.first(where: { !beforeIDs.contains($0.id) })?.id
                }
                if let targetID {
                    if let data = pendingAvatarData {
                        _ = try await store.setAgentAvatar(targetID, data: data)
                    } else if pendingRemoveAvatar {
                        _ = try await store.deleteAgentAvatar(targetID)
                    }
                }
                dismiss()
            } catch {
                onError(error.localizedDescription)
            }
        }
    }
}

struct MobileAgentWatcherEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State var watcher: Companion.AgentWatcher
    let onSave: (Companion.AgentWatcher) -> Void

    @State private var useActiveHours = false
    @State private var startHour = 8
    @State private var endHour = 18
    @State private var vipText = ""
    @State private var ignoreText = ""
    @State private var keywordsText = ""

    private static let intervalChoices = [1, 3, 5, 10, 15, 30, 60, 120]

    private var isThreadsWatcher: Bool { watcher.kind == "assignedThreads" }

    var body: some View {
        NavigationStack {
            Form {
                Section("Source") {
                    TextField("Name", text: $watcher.name)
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
                        TextField("Inbox URL", text: $watcher.url)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                        HStack(spacing: 8) {
                            Button("Outlook Web") { watcher.url = "https://outlook.cloud.microsoft/mail/inbox" }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                            Button("Gmail") { watcher.url = "https://mail.google.com/mail/u/0/#inbox" }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                        }
                    } else if watcher.kind == "appleMail" {
                        TextField("Account domain", text: $watcher.account)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    } else if isThreadsWatcher {
                        Text("Batches compact diffs from settled or archived threads in this Agent's scope, ignoring turns triggered by this Agent itself.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    Picker(isThreadsWatcher ? "When threads change" : "Delivery", selection: $watcher.mode) {
                        if isThreadsWatcher {
                            Text("Quiet sync · ask on follow-ups").tag("askInChat")
                            Text("Sync memory silently only").tag("quietTriage")
                        } else {
                            Text("Ask me in chat").tag("askInChat")
                            Text("Quiet triage to memory").tag("quietTriage")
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
                        Picker("From", selection: $startHour) {
                            ForEach(0..<24, id: \.self) { h in Text(Self.hourLabel(h)).tag(h) }
                        }
                        Picker("To", selection: $endHour) {
                            ForEach(0..<24, id: \.self) { h in Text(Self.hourLabel(h)).tag(h) }
                        }
                    }
                }

                Section {
                    if isThreadsWatcher {
                        Toggle("Stay silent when nothing needs you", isOn: $watcher.smartFilter)
                        TextField("Ignore threads (titles)", text: $ignoreText)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        TextField("Only watch keywords", text: $keywordsText)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    } else {
                        Toggle("Smart filter", isOn: $watcher.smartFilter)
                        Toggle("Unread emails only", isOn: $watcher.unreadOnly)
                        TextField("Always flag (VIP senders)", text: $vipText)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        TextField("Always ignore (senders / domains)", text: $ignoreText)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        TextField("Only include keywords", text: $keywordsText)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                    TextEditor(text: $watcher.filterPrompt)
                        .frame(minHeight: 72)
                } header: {
                    Text(isThreadsWatcher ? "Filtering & Guidance" : "Smart Filtering")
                } footer: {
                    Text(isThreadsWatcher
                         ? "Silently keeps memory synced without pinging you unless an external follow-up or cross-thread handoff comes up."
                         : "Skips newsletters, receipts, calendar replies, and automated alerts before messaging you. Add plain-English instructions above.")
                }
            }
            .navigationTitle("Configure Watcher")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { save() }
                        .disabled(watcher.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .onAppear {
                if let s = watcher.activeStartHour, let e = watcher.activeEndHour {
                    useActiveHours = true; startHour = s; endHour = e
                }
                vipText = watcher.vipSenders.joined(separator: ", ")
                ignoreText = watcher.ignoreSenders.joined(separator: ", ")
                keywordsText = watcher.includeKeywords.joined(separator: ", ")
            }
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

/// Circular profile picture for an Agent on mobile, cached in MobileImageCache
/// and falling back to its tinted scope icon when unset.
struct MobileAgentAvatar: View {
    @Environment(MobileStore.self) private var store
    let agent: Companion.Agent
    var size: CGFloat = 36

    @State private var image: UIImage?

    private var iconName: String {
        if agent.effectiveScopes.count > 1 { return "square.stack" }
        return agent.scopeKind == "studio" ? "paintpalette" : agent.scopeKind == "project" ? "folder" : "tray"
    }

    private var cacheKey: String {
        MobileStore.agentAvatarCacheKey(id: agent.id, updatedAt: agent.avatarUpdatedAt)
    }

    var body: some View {
        let shown = image ?? (agent.avatarUpdatedAt != nil ? store.imageCache.memoryImage(cacheKey, maxPixels: 256) : nil)
        ZStack {
            if let shown {
                Image(uiImage: shown)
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
        .overlay(Circle().strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.75))
        .accessibilityHidden(true)
        .task(id: cacheKey) {
            guard agent.avatarUpdatedAt != nil else {
                image = nil
                return
            }
            image = await store.agentAvatar(agent.id, updatedAt: agent.avatarUpdatedAt)
        }
    }
}

/// Top-level mobile Agents list: scoped Agents kept separate from Projects, Hubs, and Chats.
/// Tapping any Agent opens its live conversation in the surrounding ChatListView detail pane.
struct MobileAgentsList: View {
    @Environment(MobileStore.self) private var store
    let query: String
    let selectedID: UUID?
    let listSearchField: AnyView?
    let agentChats: [Companion.ChatSummary]
    @Binding var adding: Bool
    let open: (Companion.ChatSummary) -> Void
    let openByID: (UUID) -> Void
    var openOnHost: ((Companion.ChatSummary, MobileStore) -> Void)? = nil
    var openByIDOnHost: ((UUID, MobileStore) -> Void)? = nil

    private struct HostedAgent: Identifiable {
        let agent: Companion.Agent
        let owner: MobileStore
        var id: String { "\(owner.computerKey)-\(agent.id.uuidString)" }
    }

    private struct HostedFallbackChat: Identifiable {
        let chat: Companion.ChatSummary
        let owner: MobileStore
        var id: String { "\(owner.computerKey)-\(chat.id.uuidString)" }
    }

    private var pairedStores: [MobileStore] {
        let paired = store.hosts?.paired ?? []
        return paired.isEmpty ? [store] : paired
    }

    private var isMultiHost: Bool { pairedStores.count > 1 }
    private var primaryHost: MobileStore { store.hosts?.primaryStudioHost ?? store }

    private var orderedStores: [MobileStore] {
        let preferred = primaryHost
        return pairedStores.sorted { a, b in
            let pa = a === preferred ? 0 : (a === store ? 1 : 2)
            let pb = b === preferred ? 0 : (b === store ? 1 : 2)
            return pa < pb
        }
    }

    private func openChat(_ chat: Companion.ChatSummary, on owner: MobileStore) {
        if let openOnHost { openOnHost(chat, owner) } else { open(chat) }
    }

    private func openSession(_ id: UUID, on owner: MobileStore) {
        if let openByIDOnHost { openByIDOnHost(id, owner) } else { openByID(id) }
    }

    @State private var editing: HostedAgent?
    @State private var viewingMemoryFor: HostedAgent?
    @State private var runningIDs: Set<UUID> = []
    @State private var actionProblem: String?

    private var hostedAgents: [HostedAgent] {
        var result: [HostedAgent] = []
        var seenAgentIDs = Set<UUID>()
        var seenSessionIDs = Set<UUID>()
        for owner in orderedStores {
            for agent in owner.latestAgents?.agents ?? [] {
                guard seenAgentIDs.insert(agent.id).inserted,
                      seenSessionIDs.insert(agent.sessionID).inserted else { continue }
                result.append(HostedAgent(agent: agent, owner: owner))
            }
        }
        return result
    }

    private func ownerAgentChats(for owner: MobileStore) -> [Companion.ChatSummary] {
        if !isMultiHost && owner === store { return agentChats }
        return (owner.chatList?.groups ?? [])
            .filter { $0.kind == .agents }
            .flatMap(\.chats)
    }

    private var needle: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func childChats(for agent: Companion.Agent, on owner: MobileStore) -> [Companion.ChatSummary] {
        let all = (owner.chatList?.groups ?? []).flatMap(\.chats)
        let ownAgents = ownerAgentChats(for: owner)
        var seen = Set<UUID>([agent.sessionID])
        var kids: [Companion.ChatSummary] = []
        for chat in ownAgents + all where chat.id != agent.sessionID && chat.workOf == nil {
            let belongs = chat.sidechatOf == agent.sessionID
                || chat.sidequestOf == agent.sessionID
                || chat.agentID == agent.id
            guard belongs, seen.insert(chat.id).inserted else { continue }
            kids.append(chat)
        }
        return kids.sorted { a, b in
            if a.isWaitingOnYou != b.isWaitingOnYou { return a.isWaitingOnYou }
            if a.isRunning != b.isRunning { return a.isRunning }
            return a.updatedAt > b.updatedAt
        }
    }

    private var filteredAgents: [HostedAgent] {
        guard !needle.isEmpty else { return hostedAgents }
        return hostedAgents.filter { item in
            let agent = item.agent
            let summaryTitle = ownerAgentChats(for: item.owner).first(where: { $0.id == agent.sessionID })?.title ?? ""
            let childMatch = childChats(for: agent, on: item.owner).contains { $0.title.localizedCaseInsensitiveContains(needle) }
            return agent.name.localizedCaseInsensitiveContains(needle)
                || agent.allScopesLabel.localizedCaseInsensitiveContains(needle)
                || (agent.lastSummary?.localizedCaseInsensitiveContains(needle) ?? false)
                || summaryTitle.localizedCaseInsensitiveContains(needle)
                || (isMultiHost && item.owner.computerLabel.localizedCaseInsensitiveContains(needle))
                || childMatch
        }
    }

    private var fallbackChats: [HostedFallbackChat] {
        let knownSessions = Set(hostedAgents.map(\.agent.sessionID))
        let knownAgentIDs = Set(hostedAgents.map(\.agent.id))
        var result: [HostedFallbackChat] = []
        var seenSessions = knownSessions
        for owner in orderedStores {
            for chat in ownerAgentChats(for: owner) {
                guard !seenSessions.contains(chat.id) else { continue }
                if let aid = chat.agentID, knownAgentIDs.contains(aid) { continue }
                if let parent = chat.sidechatOf ?? chat.workOf ?? chat.sidequestOf, knownSessions.contains(parent) { continue }
                if !needle.isEmpty,
                   !chat.title.localizedCaseInsensitiveContains(needle),
                   !(isMultiHost && owner.computerLabel.localizedCaseInsensitiveContains(needle)) {
                    continue
                }
                seenSessions.insert(chat.id)
                result.append(HostedFallbackChat(chat: chat, owner: owner))
            }
        }
        return result
    }

    private var scopeColors: [String: Color] {
        ScopeColor.assign(hostedAgents.map(\.agent.primaryScopeColorKey))
    }

    private func refreshAllHosts(force: Bool = false) async {
        await withTaskGroup(of: Void.self) { group in
            for mac in pairedStores {
                group.addTask { @MainActor in
                    if force { await mac.loadChats(force: true) }
                    _ = try? await mac.loadAgents()
                    if force || mac.hubList == nil {
                        await mac.loadHubs()
                    }
                    if force || mac.skills.isEmpty {
                        await mac.loadSkills()
                    }
                }
            }
        }
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                if let listSearchField {
                    listSearchField
                }
                ForEach(orderedStores, id: \.computerKey) { mac in
                    if let problem = mac.problem {
                        MobileProblemCard(isMultiHost ? "\(mac.computerLabel): \(problem)" : problem, updated: mac.chatsUpdatedAt) {
                            await mac.loadChats(force: true)
                            _ = try? await mac.loadAgents()
                        }
                    }
                }
                if filteredAgents.isEmpty && fallbackChats.isEmpty {
                    emptyView
                } else {
                    ForEach(filteredAgents) { item in
                        agentCard(item)
                    }
                    ForEach(fallbackChats) { item in
                        fallbackChatCard(item)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(uiColor: .systemGroupedBackground))
        .environment(\.scopeColors, scopeColors)
        .accessibilityIdentifier("agents-page")
        .task {
            await refreshAllHosts(force: false)
        }
        .refreshable {
            await refreshAllHosts(force: true)
        }
        .sheet(isPresented: $adding) {
            MobileAgentEditorSheet(existing: nil, initialScope: nil) { actionProblem = $0 }
                .environment(primaryHost)
        }
        .sheet(item: $editing) { item in
            MobileAgentEditorSheet(existing: item.agent, initialScope: nil) { actionProblem = $0 }
                .environment(item.owner)
        }
        .sheet(item: $viewingMemoryFor) { item in
            MobileAgentMemorySheet(agent: item.agent)
                .environment(item.owner)
        }
        .alert("Couldn't Update Agent", isPresented: Binding(get: { actionProblem != nil }, set: { if !$0 { actionProblem = nil } })) {
            Button("OK", role: .cancel) { actionProblem = nil }
        } message: { Text(actionProblem ?? "") }
    }

    @ViewBuilder
    private var emptyView: some View {
        if !needle.isEmpty {
            ContentUnavailableView.search(text: query)
                .padding(.top, 24)
        } else {
            VStack(alignment: .leading, spacing: 12) {
                ContentUnavailableView {
                    Label("No Agents yet", systemImage: store.viewIcon(.agents))
                } description: {
                    Text("Create a scoped Agent for a Hub, a project, or General work. Each keeps its own chat, memory, and automations.")
                } actions: {
                    Button { adding = true } label: { Label("New Agent", systemImage: "plus") }
                        .buttonStyle(.borderedProminent)
                }
            }
            .padding(.top, 16)
        }
    }

    static func ago(_ date: Date) -> String {
        let s = max(0, Int(Date().timeIntervalSince(date)))
        if s < 60 { return "just now" }
        if s < 3600 { return "\(s / 60)m ago" }
        if s < 86_400 { return "\(s / 3600)h ago" }
        return "\(s / 86_400)d ago"
    }

    private func inlineFinding(for agent: Companion.Agent) -> String? {
        if !agent.enabled { return "Paused" }
        if let problem = (agent.watchers ?? []).first(where: { $0.enabled && !($0.lastProblem ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })?.lastProblem {
            return problem.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return nil
    }

    private func agentCard(_ item: HostedAgent) -> some View {
        let agent = item.agent
        let owner = item.owner
        let summary = ownerAgentChats(for: owner).first(where: { $0.id == agent.sessionID })
            ?? owner.directoryChats.first(where: { $0.id == agent.sessionID })
        let isSelected = selectedID == agent.sessionID
        let running = agent.isRunning == true || runningIDs.contains(agent.id) || summary?.isRunning == true
        let waiting = summary?.isWaitingOnYou == true
        let scopeTint = scopeColors[agent.primaryScopeColorKey.lowercased()] ?? Color.accentColor
        let displayScope = agent.displayScopeLabel
        let showScopeSubtitle = !displayScope.isEmpty
            && displayScope.caseInsensitiveCompare(agent.name) != .orderedSame
        let finding = inlineFinding(for: agent)

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Button {
                    if let summary { openChat(summary, on: owner) } else { openSession(agent.sessionID, on: owner) }
                } label: {
                    HStack(spacing: 10) {
                        ZStack(alignment: .bottomTrailing) {
                            MobileAgentAvatar(agent: agent, size: 40)
                                .environment(owner)
                            if waiting {
                                Circle()
                                    .fill(Color.orange)
                                    .frame(width: 11, height: 11)
                                    .overlay(Circle().stroke(Color(uiColor: .secondarySystemGroupedBackground), lineWidth: 2))
                                    .offset(x: 1, y: 1)
                            }
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 5) {
                                Text(agent.name)
                                    .font(.headline)
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                if isMultiHost {
                                    ComputerIcon(owner.defaultComputerLabel, displayName: owner.computerLabel)
                                }
                            }
                            if showScopeSubtitle || finding != nil {
                                HStack(spacing: 4) {
                                    if showScopeSubtitle {
                                        Text(displayScope)
                                            .font(.caption.weight(.medium))
                                            .foregroundStyle(scopeTint)
                                            .lineLimit(1)
                                    }
                                    if let finding {
                                        if showScopeSubtitle {
                                            Text("\u{00B7}")
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        }
                                        Text(finding)
                                            .font(.caption.weight(agent.enabled ? .regular : .medium))
                                            .foregroundStyle(!agent.enabled ? Color.orange : .secondary)
                                            .lineLimit(1)
                                    }
                                }
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if waiting {
                    Button {
                        if let summary { openChat(summary, on: owner) } else { openSession(agent.sessionID, on: owner) }
                    } label: {
                        Text("Needs you")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Color.orange)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(Capsule().fill(Color.orange.opacity(0.16)))
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                    .accessibilityLabel("\(agent.name) needs you")
                    .accessibilityIdentifier("agent-status-\(agent.id.uuidString)")
                } else if running {
                    HStack(spacing: 4) {
                        Text("Working\u{2026}")
                        ProgressView()
                            .controlSize(.mini)
                            .tint(Color.blue)
                    }
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(Color.blue)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(Color.blue.opacity(0.16)))
                    .fixedSize()
                    .accessibilityLabel("\(agent.name) is working")
                    .accessibilityIdentifier("agent-status-\(agent.id.uuidString)")
                } else if let skillID = agent.quickSkillID, !skillID.isEmpty {
                    let skillLabel = agent.quickSkillName ?? skillID
                    Button {
                        runningIDs.insert(agent.id)
                        Task { @MainActor in
                            defer { runningIDs.remove(agent.id) }
                            do { _ = try await owner.runAgent(agent.id, skillID: skillID) }
                            catch { actionProblem = error.localizedDescription }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "wand.and.stars")
                                .font(.caption2.weight(.semibold))
                            Text(skillLabel)
                                .lineLimit(1)
                        }
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(Capsule().fill(Color.primary.opacity(0.07)))
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                    .accessibilityLabel("Run \(skillLabel) with \(agent.name)")
                    .accessibilityIdentifier("agent-status-\(agent.id.uuidString)")
                }

                Menu {
                    quickSkillMenu(for: item)
                    Divider()
                    Button { viewingMemoryFor = item } label: {
                        Label("Memory", systemImage: "brain")
                    }
                    Button { editing = item } label: {
                        Label("Edit", systemImage: "slider.horizontal.3")
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 28, height: 28)
                        .background(Circle().fill(Color.primary.opacity(0.06)))
                        .contentShape(Circle())
                }
                .accessibilityLabel("More actions for \(agent.name)")
                .accessibilityIdentifier("agent-menu-\(agent.id.uuidString)")
            }

            let children = childChats(for: agent, on: owner)
            if !children.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(children) { child in
                        agentChildRow(child, on: owner)
                    }
                }
                .padding(.top, 2)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(isSelected ? Color.accentColor.opacity(0.14) : Color(uiColor: .secondarySystemGroupedBackground))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(waiting ? Color.orange.opacity(0.6) : isSelected ? Color.accentColor.opacity(0.55) : Color.primary.opacity(0.08), lineWidth: waiting || isSelected ? 1.5 : 1)
        )
        .opacity(owner.isStale ? 0.3 : 1)
        .contextMenu {
            quickSkillMenu(for: item)
            Button { viewingMemoryFor = item } label: {
                Label("Memory", systemImage: "brain")
            }
            Button { editing = item } label: {
                Label("Edit", systemImage: "slider.horizontal.3")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("agent-card-\(agent.id.uuidString)")
    }

    @ViewBuilder
    private func quickSkillMenu(for item: HostedAgent) -> some View {
        let agent = item.agent
        let owner = item.owner
        let allSkills = owner.skills.isEmpty ? store.skills : owner.skills
        let categories: [String] = {
            var seen: [String] = []
            for s in allSkills {
                for c in s.categories where !seen.contains(c) { seen.append(c) }
            }
            return seen
        }()
        Menu {
            Button {
                assignQuickSkill("", to: item)
            } label: {
                if agent.quickSkillID == nil {
                    Label("None (hide button)", systemImage: "checkmark")
                } else {
                    Text("None (hide button)")
                }
            }
            if !allSkills.isEmpty {
                Divider()
                if allSkills.count > 12, !categories.isEmpty {
                    ForEach(categories, id: \.self) { category in
                        let inCat = allSkills.filter { $0.categories.contains(category) }
                        if !inCat.isEmpty {
                            Menu(category) {
                                ForEach(inCat) { skill in
                                    quickSkillMenuItem(skill, item: item)
                                }
                            }
                        }
                    }
                    let uncategorized = allSkills.filter(\.categories.isEmpty)
                    if !uncategorized.isEmpty {
                        Menu("Other") {
                            ForEach(uncategorized) { skill in
                                quickSkillMenuItem(skill, item: item)
                            }
                        }
                    }
                } else {
                    ForEach(allSkills) { skill in
                        quickSkillMenuItem(skill, item: item)
                    }
                }
            }
        } label: {
            Label(
                agent.quickSkillName.map { "Quick Skill (\($0))" } ?? "Assign Quick Skill",
                systemImage: "wand.and.stars"
            )
        }
    }

    @ViewBuilder
    private func quickSkillMenuItem(_ skill: Companion.SkillSummary, item: HostedAgent) -> some View {
        Button {
            assignQuickSkill(skill.id, to: item)
        } label: {
            if item.agent.quickSkillID == skill.id {
                Label(skill.name, systemImage: "checkmark")
            } else {
                Text(skill.name)
            }
        }
    }

    private func assignQuickSkill(_ skillID: String, to item: HostedAgent) {
        Task { @MainActor in
            do {
                _ = try await item.owner.updateAgent(item.agent.id, .init(quickSkillID: skillID))
            } catch {
                actionProblem = error.localizedDescription
            }
        }
    }

    private func agentChildRow(_ child: Companion.ChatSummary, on owner: MobileStore) -> some View {
        let isChildSelected = selectedID == child.id
        let glyph = child.workOf != nil ? "arrow.turn.down.right"
            : child.sidequestOf != nil ? "point.topleft.down.to.point.bottomright.curvepath"
            : "bubble.left.and.bubble.right"
        let tag: String? = child.workOf != nil ? "Work" : child.sidechatOf != nil ? "Temp" : nil
        return Button { openChat(child, on: owner) } label: {
            HStack(spacing: 8) {
                Image(systemName: glyph)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 14)
                VStack(alignment: .leading, spacing: 1) {
                    Text(child.title)
                        .font(.subheadline.weight(isChildSelected ? .semibold : .regular))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if let sub = child.subtitle, !sub.isEmpty {
                        Text(sub)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 4)
                if let tag {
                    Text(tag)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
                if child.isWaitingOnYou {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(Color.orange)
                } else if !owner.isStale && child.isRunning {
                    ProgressView().controlSize(.mini)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(isChildSelected ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.04))
            )
            .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("agent-child-\(child.id.uuidString)")
    }

    private func fallbackChatCard(_ item: HostedFallbackChat) -> some View {
        let chat = item.chat
        let owner = item.owner
        let isSelected = selectedID == chat.id
        return Button { openChat(chat, on: owner) } label: {
            HStack(spacing: 10) {
                Image(systemName: store.viewIcon(.agents))
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text(chat.title).font(.headline).foregroundStyle(.primary).lineLimit(2)
                        if isMultiHost {
                            ComputerIcon(owner.defaultComputerLabel, displayName: owner.computerLabel)
                        }
                    }
                    if let sub = chat.subtitle, !sub.isEmpty {
                        Text(sub).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
                if !owner.isStale && chat.isRunning { ProgressView().controlSize(.mini) }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(isSelected ? Color.accentColor.opacity(0.14) : Color(uiColor: .secondarySystemGroupedBackground))
            )
        }
        .buttonStyle(.plain)
        .opacity(owner.isStale ? 0.3 : 1)
        .accessibilityIdentifier("agent-chat-\(chat.id.uuidString)")
    }
}

/// Viewer and editor for an Agent's memory files on iPhone/iPad/Duo (`projects.md`, `instructions.md`, `index.md`, `reported.md`, and notes).
struct MobileAgentMemorySheet: View {
    @Environment(MobileStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let agent: Companion.Agent

    @State private var memory: Companion.AgentMemory?
    @State private var selectedPath: String?
    @State private var editing = false
    @State private var draft = ""
    @State private var loading = false
    @State private var saving = false
    @State private var problem: String?

    private var selectedFile: Companion.AgentMemoryFile? {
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

    @ViewBuilder
    private var fileBar: some View {
        if let files = memory?.files, !files.isEmpty {
            ScrollView(.horizontal) {
                HStack(spacing: 8) {
                    ForEach(files) { file in
                        let isSelected = file.path == selectedFile?.path
                        Button {
                            selectedPath = file.path
                            editing = false
                            draft = file.content
                        } label: {
                            Text(label(for: file.path))
                                .font(.subheadline.weight(isSelected ? .semibold : .regular))
                                .foregroundStyle(isSelected ? Color.white : Color.primary)
                                .padding(.horizontal, 12).padding(.vertical, 6)
                                .background(Capsule().fill(isSelected ? Color.accentColor : Color(uiColor: .secondarySystemGroupedBackground)))
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("agent-memory-tab-\(file.path)")
                    }
                }
                .padding(.vertical, 2)
            }
            .scrollIndicators(.hidden)
        }
    }

    var body: some View {
        NavigationStack {
            Group {
                if let problem {
                    VStack(spacing: 12) {
                        Text(problem).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                        Button("Try Again") { Task { await reload() } }.buttonStyle(.bordered)
                    }
                    .padding(24)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if loading && memory == nil {
                    ProgressView("Loading memory…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let file = selectedFile {
                    if editing {
                        VStack(spacing: 0) {
                            fileBar
                                .padding(.horizontal, 16).padding(.vertical, 8)
                            Divider()
                            TextEditor(text: $draft)
                                .font(.system(.body, design: .monospaced))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                        }
                    } else {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 12) {
                                fileBar
                                HStack(spacing: 6) {
                                    Text(file.path).font(.caption.monospaced()).foregroundStyle(.secondary)
                                    if let updated = file.updatedAt {
                                        Text("\u{00B7} Updated \(MobileAgentsList.ago(updated))")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                }
                                let trimmed = file.content.trimmingCharacters(in: .whitespacesAndNewlines)
                                if trimmed.isEmpty {
                                    Text("Empty file").font(.body).foregroundStyle(.secondary)
                                } else {
                                    MarkdownText(text: file.content)
                                        .textSelection(.enabled)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(16)
                        }
                        .refreshable { await reload() }
                    }
                } else {
                    ContentUnavailableView("No Memory Files", systemImage: "brain", description: Text("This Agent hasn't saved any memory files yet."))
                }
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("Memory")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if editing {
                        Button("Cancel") {
                            if let file = selectedFile { draft = file.content }
                            editing = false
                        }
                    } else {
                        Button("Done") { dismiss() }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if let file = selectedFile {
                        if editing {
                            Button(saving ? "Saving…" : "Save") { save(file.path) }
                                .disabled(saving)
                        } else {
                            Button("Edit") {
                                draft = file.content
                                editing = true
                            }
                        }
                    }
                }
            }
            .task { await reload() }
        }
    }

    private func reload() async {
        loading = true
        defer { loading = false }
        do {
            let loaded = try await store.agentMemory(agent.id)
            memory = loaded
            problem = nil
            if selectedPath == nil || !loaded.files.contains(where: { $0.path == selectedPath }) {
                selectedPath = loaded.files.first?.path
            }
            if !editing, let current = selectedFile { draft = current.content }
        } catch {
            problem = error.localizedDescription
        }
    }

    private func save(_ path: String) {
        saving = true
        Task { @MainActor in
            defer { saving = false }
            do {
                let updated = try await store.writeAgentMemory(agent.id, path: path, content: draft)
                memory = updated
                problem = nil
                editing = false
            } catch {
                problem = error.localizedDescription
            }
        }
    }
}
