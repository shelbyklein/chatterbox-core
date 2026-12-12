import SwiftUI

/// A widget tap creates a blank ordinary chat, without sending a message or agent turn.
struct MobileWidgetNewChat: View {
    let shortcut: WidgetChatShortcut
    let created: (UUID) -> Void
    @Environment(MobileStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var starting = false
    @State private var attempted = false
    @State private var problem: String?

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                if let problem {
                    MobileProblemCard(problem)
                    Button("Try Again") { Task { await begin() } }
                        .buttonStyle(.borderedProminent).accessibilityIdentifier("widget-chat-retry")
                } else {
                    ProgressView("Opening \(shortcut.title)…")
                }
            }
            .padding(24)
            .navigationTitle("\(shortcut.modelTitle) · Medium")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(starting)
                }
            }
            .interactiveDismissDisabled(starting)
            .task {
                guard !attempted else { return }
                attempted = true
                await begin()
            }
        }
    }

    @MainActor private func begin() async {
        guard !starting else { return }
        starting = true; problem = nil
        do {
            let detail = try await store.newChat(in: nil, backend: shortcut.rawValue,
                settings: .init(model: shortcut.model, effort: shortcut.effort))
            created(detail.summary.id)
            dismiss()
        } catch {
            problem = error.localizedDescription
        }
        starting = false
    }
}

/// Draft locally until Start or Send. The regular chat composer handles delivery.
struct MobileNewChatSheet: View {
    struct Studio: Identifiable, Hashable { var id: UUID; var name: String }
    struct HubOption: Identifiable, Hashable { var id: UUID; var name: String }
    let studios: [Studio]
    var hubs: [HubOption] = []
    let start: (Companion.ChatDetail) -> Void
    @State var studio: UUID?
    @State var hub: UUID? = nil
    @State var spaceFolder: String? = nil
    /// New Project: the chat starts, then becomes the project of the folder chosen here.
    @State private var newProject = false
    @Environment(MobileStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var picks = Companion.SettingsRequest()
    @State private var options: Companion.ChatOptions?
    @State private var problem: String?
    @State private var starting = false
    @State private var message = ""
    @State private var revision = 0
    @State private var loadedRevision: Int?
    @State private var confirmingDiscard = false
    @State private var unpromotedChat: Companion.ChatDetail?
    @State private var showingSettings = false
    @FocusState private var typing: Bool
    /// Its name; empty: named from the first message.
    @State private var name = ""
    /// Put on the Desk: a task for it there, named from the first message.
    @State private var putOnDesk = false
    /// Combined goal for the Desk task (what done looks like together).
    @State private var deskGoal = ""
    /// New Project's folder on the Mac: the folder itself, or the parent of a new subfolder.
    @State private var folder = ""
    @State private var createFolder = true
    @State private var folderName = ""
    @State private var browsing = false

    private var destination: String {
        if newProject { return "New Project" }
        if let hub { return hubs.first { $0.id == hub }?.name ?? "Hub" }
        if let studio { return studios.first { $0.id == studio }?.name ?? "Studio" }
        return "Chats"
    }

    private func move(toHub id: UUID? = nil, studioID: UUID? = nil, project: Bool = false) {
        if studio != studioID { revision += 1 }
        if hub != id { spaceFolder = nil }
        hub = id
        studio = studioID
        newProject = project
        if project { typing = false }
    }

    private func spacePicker(in hubID: UUID) -> some View {
        let spaces = store.hubList?.hubs.first { $0.id == hubID }?.spaces.filter {
            $0.folder?.isEmpty == false
        } ?? []
        return Picker("Space", selection: $spaceFolder) {
            Text("Hub only").tag(nil as String?)
            ForEach(spaces) { space in
                Text(space.name).tag(space.folder)
            }
        }
        .pickerStyle(.menu)
        .disabled(spaces.isEmpty)
        .accessibilityIdentifier("new-chat-space")
        .onChange(of: spaces.map(\.folder)) { _, folders in
            if !folders.contains(spaceFolder) { spaceFolder = nil }
        }
    }

    private var projectFolderName: String {
        let typed = folderName.trimmingCharacters(in: .whitespacesAndNewlines)
        return typed.isEmpty ? name.trimmingCharacters(in: .whitespacesAndNewlines) : typed
    }
    private var projectReady: Bool {
        !newProject || (!folder.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && (!createFolder || !projectFolderName.isEmpty))
    }

    private var hasMessage: Bool {
        !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var hasDraft: Bool {
        hasMessage || !name.isEmpty || !folderName.isEmpty || !deskGoal.isEmpty
    }

    private var ready: Bool {
        loadedRevision == revision && options != nil && !starting && projectReady
    }

    private var accent: Color {
        options.map { mobileProviderColor(CompactModelPicker.provider($0)) } ?? .secondary
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    HStack(spacing: 10) {
                        destinationMenu
                        Spacer(minLength: 0)
                        Button {
                            putOnDesk.toggle()
                        } label: {
                            Label("Desk", systemImage: putOnDesk ? "checkmark" : "lamp.desk")
                                .font(.subheadline.weight(.medium)).fixedSize()
                                .padding(.horizontal, 14).frame(minHeight: 42)
                                .foregroundStyle(putOnDesk ? Color(uiColor: .systemBackground) : .primary)
                                .background(putOnDesk ? Color.primary : Color.primary.opacity(0.07), in: Capsule())
                        }
                        .accessibilityLabel("Put on the Desk")
                        .accessibilityAddTraits(putOnDesk ? .isSelected : [])
                        .accessibilityIdentifier("new-chat-desk")
                    }
                    if let hub {
                        HStack {
                            Label("Space", systemImage: "folder")
                            Spacer(minLength: 8)
                            spacePicker(in: hub).labelsHidden().tint(.accentColor)
                        }
                        .font(.subheadline.weight(.medium))
                        .padding(.horizontal, 14).frame(minHeight: 44)
                        .background(Color.primary.opacity(0.07), in: Capsule())
                    }
                    if newProject { projectOptions }
                    composer
                    if let problem {
                        HStack {
                            Text(problem).font(.footnote).foregroundStyle(.orange)
                            if loadedRevision != revision {
                                Button("Retry") { revision += 1 }.font(.subheadline.bold())
                            }
                        }
                    }
                    if let options {
                        CompactModelPicker(options: options, browsing: .constant(nil),
                                           apply: choose, quickSwitchOnly: true)
                            .id(showingSettings)
                    }
                    if !newProject { nameField }
                    if putOnDesk {
                        Label("This chat will be added to your Desk.", systemImage: "lamp.desk")
                            .font(.subheadline).foregroundStyle(.secondary)
                        TextField("Goal for this task (optional)", text: $deskGoal, axis: .vertical)
                            .lineLimit(1...4).accessibilityIdentifier("new-chat-desk-goal")
                            .padding(14).background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 14))
                    }
                }
                .buttonStyle(.plain)
                .frame(maxWidth: 550)
                .padding(.horizontal, 16).padding(.vertical, 12)
                .frame(maxWidth: .infinity)
                .disabled(starting)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle(newProject ? "New Project" : "New Chat")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        if hasDraft { confirmingDiscard = true } else { dismiss() }
                    } label: { Image(systemName: "xmark") }
                    .accessibilityLabel("Cancel").disabled(starting)
                    .confirmationDialog("Discard this draft?", isPresented: $confirmingDiscard, titleVisibility: .visible) {
                        Button("Discard draft", role: .destructive) { dismiss() }
                        Button("Keep editing", role: .cancel) {}
                    }
                }
                if typing {
                    ToolbarItem(placement: .confirmationAction) {
                        Button { typing = false } label: { Image(systemName: "keyboard.chevron.compact.down") }
                            .accessibilityLabel("Hide keyboard")
                    }
                }
            }
            .task(id: revision) { await load() }
            .sheet(isPresented: $browsing) {
                MacProjectFolderPicker(initialPath: folder.isEmpty ? nil : folder) { folder = $0 }
            }
            .sheet(isPresented: $showingSettings) {
                if let options {
                    ChatSettingsSheet(options: options, apply: choose)
                }
            }
        }
        .interactiveDismissDisabled(hasDraft || starting)
        .alert("Couldn’t set up the project", isPresented: Binding(
            get: { unpromotedChat != nil },
            set: { if !$0 { unpromotedChat = nil } }
        ), presenting: unpromotedChat) { chat in
            Button("Open Chat") { dismiss(); start(chat) }
        } message: { _ in
            Text([problem, hasMessage ? "Your message is saved as an unsent draft." : nil,
                  "The chat is in Chats. Use Make Project in its menu to try again."].compactMap { $0 }.joined(separator: " "))
        }
    }

    private var destinationMenu: some View {
        Menu {
            Button { move() } label: { Label("Chats", systemImage: "bubble.left.and.bubble.right") }
            if !hubs.isEmpty {
                Section("Hubs") {
                    ForEach(hubs) { item in
                        Button(item.name) { move(toHub: item.id) }
                    }
                }
            }
            if !studios.isEmpty {
                Section("Studios") {
                    ForEach(studios) { item in Button(item.name) { move(studioID: item.id) } }
                }
            }
            Section {
                Button { move(project: true) } label: { Label("New Project…", systemImage: "folder.badge.plus") }
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: newProject ? "folder" : hub != nil ? "atom" : studio != nil ? "paintpalette" : "bubble.left.and.bubble.right")
                Text(destination).lineLimit(1).truncationMode(.middle)
                Image(systemName: "chevron.down").font(.caption2.bold()).foregroundStyle(.secondary)
            }
            .font(.subheadline.weight(.medium))
            .padding(.horizontal, 14).frame(minHeight: 42)
            .background(Color.primary.opacity(0.07), in: Capsule())
        }
        .accessibilityLabel("Start in \(destination)")
        .accessibilityIdentifier("new-chat-place")
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 12) {
            TextField("What would you like to do?", text: $message, axis: .vertical)
                .font(.body).lineLimit(3...7).focused($typing)
                .accessibilityIdentifier("new-chat-message")
            Divider()
            HStack(spacing: 10) {
                if let options {
                    modelButton(options)
                } else {
                    ProgressView().controlSize(.small)
                    Text("Loading models…").font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Button { begin() } label: {
                    HStack(spacing: 5) {
                        if starting { ProgressView().controlSize(.small) }
                        else {
                            Text(hasMessage ? "Send" : "Start").font(.subheadline.bold())
                            Image(systemName: hasMessage ? "arrow.up" : "arrow.right").font(.subheadline.bold())
                        }
                    }
                    .fixedSize().frame(minWidth: 78, minHeight: 44)
                    .foregroundStyle(Color(uiColor: .systemBackground))
                    .background(Color.primary, in: Capsule())
                    .opacity(ready ? 1 : 0.35)
                }
                .disabled(!ready)
                .accessibilityIdentifier("new-chat-start")
            }
        }
        .padding(16)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 22))
        .overlay(RoundedRectangle(cornerRadius: 22).strokeBorder(accent.opacity(typing ? 0.85 : 0.42), lineWidth: 1.25))
    }

    private func modelButton(_ options: Companion.ChatOptions) -> some View {
        let mode = options.modes.first { $0.id == options.mode }
        let provider = CompactModelPicker.provider(options)
        let icon = Backend(rawValue: provider).map { Image($0.iconName) }
            ?? Image(systemName: provider == "open" ? "desktopcomputer" : "cloud.fill")
        return Button {
            typing = false
            showingSettings = true
        } label: {
            HStack(spacing: 8) {
                icon.resizable().scaledToFit().frame(width: 20, height: 20).foregroundStyle(accent)
                VStack(alignment: .leading, spacing: 3) {
                    Text(ChatSettingsLabels.chip(options) ?? options.model).font(.subheadline.weight(.semibold))
                        .lineLimit(2).minimumScaleFactor(0.88)
                    HStack(spacing: 4) {
                        if options.fastMode == true { Image(systemName: "bolt.fill") }
                        if let mode {
                            Image(systemName: mode.isUnrestricted ? "exclamationmark.shield" : "shield")
                            Text(mode.title).lineLimit(1)
                        }
                    }
                    .font(.caption).foregroundStyle(mode?.isUnrestricted == true ? Color.orange : .secondary)
                }
                Image(systemName: "chevron.down").font(.caption2.bold()).foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.leading).frame(minHeight: 44).contentShape(Rectangle())
        }
        .accessibilityHint("Change model, effort and permissions")
        .accessibilityIdentifier("new-chat-model")
    }

    private var nameField: some View {
        HStack {
            Image(systemName: "textformat").foregroundStyle(.secondary)
            TextField(newProject ? "Project name" : "Name this chat (optional)", text: $name)
                .accessibilityIdentifier("new-chat-name")
        }
        .font(.subheadline).padding(14)
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 14))
    }

    private var projectOptions: some View {
        VStack(alignment: .leading, spacing: 12) {
            nameField
            Button { browsing = true } label: {
                HStack {
                    Label(folder.isEmpty ? "Choose a Mac Folder" : folder, systemImage: "folder")
                        .lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Image(systemName: "chevron.right").font(.caption)
                }.frame(minHeight: 40).contentShape(Rectangle())
            }
            .accessibilityIdentifier("new-project-browse")
            .accessibilityValue(folder)
            Toggle("Create a new subfolder", isOn: $createFolder)
                .accessibilityIdentifier("new-project-create-folder")
            if createFolder {
                TextField(name.isEmpty ? "Folder name" : name, text: $folderName)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .accessibilityIdentifier("new-project-folder-name")
                    .padding(12).background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
            }
        }
        .font(.subheadline)
    }


    private func choose(_ change: Companion.SettingsRequest) {
        picks.add(change, backend: options?.backend)
        revision += 1
    }

    private func load() async {
        let request = revision
        problem = nil
        do {
            let fresh = try await store.newChatOptions(picks, studio: studio)
            guard !Task.isCancelled, request == revision else { return }
            options = fresh
            loadedRevision = request
        } catch {
            guard !Task.isCancelled, request == revision else { return }
            problem = error.localizedDescription
        }
    }

    private func begin() {
        guard ready, let options else { return }
        typing = false
        starting = true
        Task {
            do {
                // The settings as shown, so the chat starts exactly as picked.
                let settings = Companion.SettingsRequest(model: options.model, effort: options.effort, mode: options.mode, fastMode: options.fastMode,
                                                         openModel: options.openModel, bedrockModel: options.bedrockModel)
                var detail = try await store.newChat(in: newProject ? nil : studio,
                                                      hub: newProject ? nil : hub,
                                                      spaceFolder: newProject ? nil : spaceFolder,
                                                      backend: options.backend, preset: picks.preset,
                                                      settings: settings, title: name, desk: putOnDesk, deskGoal: putOnDesk ? deskGoal : nil)
                if newProject {
                    // The fresh chat becomes the folder's project chat, before its first message.
                    do {
                        detail = try await store.promote(detail.summary.id, using: .init(kind: .project,
                            folder: folder.trimmingCharacters(in: .whitespacesAndNewlines),
                            newFolderName: createFolder ? projectFolderName : nil))
                    } catch {
                        // Creation succeeded. Don't offer another Send into a different chat.
                        if hasMessage { store.composer(for: detail.summary.id).text = message }
                        problem = error.localizedDescription
                        unpromotedChat = detail
                        await store.loadChats(force: true)
                        return
                    }
                }
                if hasMessage {
                    let draft = store.composer(for: detail.summary.id)
                    draft.text = message
                    draft.sendPending = true
                }
                dismiss()
                start(detail)
                await store.loadChats(force: true)
                await store.loadHubs(force: true)
            } catch {
                problem = error.localizedDescription
                starting = false
            }
        }
    }
}
