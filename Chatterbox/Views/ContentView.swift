import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var chatToolbar = ChatToolbarBridge()
    @State private var windowToolbarOwner: WindowToolbar?
    @State private var chatSwitch: ChatSwitchTransition
    /// The showing chat's right panel, so the sidebar makes room for it.
    @State private var mainInspector: InspectorSize?
    @State private var commandCenter: CommandCenterLayout
    @AppStorage("macActivitySidebarCards") private var activityCards = true
    @AppStorage("macProjectsSidebarCards") private var projectsCards = true
    @AppStorage("macChatsSidebarCards") private var chatsCards = false
    @AppStorage("macStudioSidebarCards") private var studioCards = false
    /// Pinned threads: "list" (compact rows), "cards1" or "cards2" (cards in one or two columns).
    @AppStorage("macPinnedLayout") private var pinnedLayout = "cards1"
    private var sidebarCards: Bool { model.showingActivity ? activityCards : model.showingStudiosSidebar ? studioCards : model.showingChatsSidebar ? chatsCards : projectsCards }
    @State private var archiveSearch = ""
    private var machineFilter: MacMachineFilter { .shared }
    private var computerFilter: String { machineFilter.selected }
    @AppStorage("sidebarSectionWeights") private var sectionWeights = "1,1,1"
    @AppStorage("sidebarStudiosCollapsed") private var studiosCollapsed = false
    @AppStorage("sidebarChatsCollapsed") private var chatsCollapsed = false
    /// While a divider is dragged: the weights it started from.
    @State private var dragStartWeights: [Double]?
    @State private var pendingDelete: ChatSession?
    @State private var renamingProject: ChatSession?
    /// The project whose Automations window is open.
    @State private var automationsFor: ChatSession?
    @State private var toolsFor: ChatSession?
    @State private var sidequestFrom: ChatSession?
    @State private var sidequestTask = ""
    @State private var sidequestBackend: Backend = .claude
    @State private var movingToSpace: ChatSession?
    @State private var errandFrom: ChatSession?
    /// "Start a Work Thread…" from a session's menu: the front thread it starts from.
    @State private var workFrom: ChatSession?
    @State private var errandTask = ""
    @State private var errandFiles: [URL] = []
    @State private var errandAgent: Backend = .claude
    @State private var worktreeParent: ChatSession?
    @State private var worktreeName = ""
    @State private var removingWorktree: ChatSession?
    @State private var worktreeError: String?
    @State private var projectNickname = ""
    @State private var renamingChat: ChatSession?
    /// Why Make Project didn't work, for its alert.
    @State private var promotionProblem: String?
    @State private var chatTitle = ""
    /// True while ⌘ is held on its own: the sidebar shows each chat's ⌘-number.
    @State private var taggingSession: ChatSession?
    @State private var newTag = ""
    @State private var showingNewChatCategory = false
    @State private var editingChatCategory: ChatCategory?
    @State private var categorizingSession: ChatSession?
    @AppStorage("sidebarGroupChatsByCategory") private var groupChatsByCategory = true
    @State private var searchText = ""
    @State private var pinnedContentHeight: CGFloat = 1
    @State private var namingStudio = false
    @State private var studioName = ""
    @State private var studioDestinationID: UUID?
    /// The chat that goes into the Studio being named, when making one from a chat.
    @State private var studioFromChat: ChatSession?
    @State private var renamingStudio: Studio?
    /// The Studio a dragged chat is over, which lights up.
    @State private var dropStudio: UUID?
    /// Show only projects with this tag; empty shows everything.
    /// Active tag pills, comma-separated (a single tag, as before, still works).
    @AppStorage("sidebarTagFilter") private var tagFilter = ""
    @AppStorage("sidebarChatTagFilter") private var chatTagFilter = ""
    @AppStorage("sidebarTagPills") private var showsTagPills = true
    @AppStorage("sidebarRowSpacing") private var sidebarRowSpacing = 0.0
    @AppStorage(Theme.schemeKey) private var themeScheme = "system"
    @AppStorage(Theme.backgroundKey) private var themeBackground = "standard"
    @AppStorage(Theme.highlightKey) private var themeHighlight = "default"
    @AppStorage(ProjectSort.key) private var projectSort = ProjectSort.recent
    @AppStorage("sidebarProjectActivity") private var projectActivity = ProjectActivity.all
    @AppStorage(ProjectSort.chatsKey) private var chatSort = ProjectSort.recent
    @AppStorage("sidebarChatActivity") private var chatActivity = ProjectActivity.all
    @AppStorage(ProjectSort.studiosKey) private var studioSort = ProjectSort.recent
    @AppStorage("sidebarStudioActivity") private var studioActivity = ProjectActivity.all
    private let appearance = ReaderStyleSettings()

    @MainActor init(chatSwitch: ChatSwitchTransition? = nil, commandCenter: CommandCenterLayout? = nil) {
        _chatSwitch = State(initialValue: chatSwitch ?? ChatSwitchTransition())
        _commandCenter = State(initialValue: commandCenter ?? CommandCenterLayout())
    }

    var body: some View {
        Group {
        if StudioClient.shared.active && !StudioClient.shared.inChats {
            StudioWorkspace(client: .shared, newChat: { model.askNewChat() }) {
                StudioClient.shared.leave()
                if let chat = model.chatterboxProject { model.openInCurrentSidebar(chat) }
            }
            .modifier(ThemedWindow(scheme: themeScheme, background: themeBackground, highlight: themeHighlight))
            .background(toolbarReader)
        } else { localContent }
        }
        .environment(\.readerStyle, appearance.style)
        .sheet(item: Binding(get: { model.namingNewSession }, set: { model.namingNewSession = $0 })) { request in
            NewSessionSheet(request: request).environment(model)
        }
        .alert("Background service",isPresented:Binding(get:{RuntimeClient.usesDaemon && RuntimeClient.shared.connected && RuntimeClient.shared.problem != nil},set:{if !$0{RuntimeClient.shared.clearProblem()}})){
            Button("OK"){RuntimeClient.shared.clearProblem()}
        } message:{Text(RuntimeClient.shared.problem ?? "")}
    }

    @ViewBuilder private var localContent: some View {
        #if DEBUG
        // Render tests: just the sidebar, since the system's glass sidebar can't be captured offscreen.
        if ProcessInfo.processInfo.environment["CHATTERBOX_TEST_SIDEBAR_ONLY"] != nil {
            sidebarPane
                .frame(width: Double(ProcessInfo.processInfo.environment["CHATTERBOX_TEST_SIDEBAR_ONLY"] ?? "") ?? 280)
                .background(Theme.sidebar(themeBackground) ?? Color(nsColor: .windowBackgroundColor))
        } else {
            splitView
        }
        #else
        splitView
        #endif
    }

    private var sidebarPane: AnyView {
        return AnyView(VStack(spacing: 0) {
            HStack(spacing: 8) {
                HStack {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Search", text: $searchText).textFieldStyle(.plain)
                        .accessibilityIdentifier("sidebar-search")
                }
                .padding(10)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
                #if DEBUG
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { SidebarDebug.search = $0 }
                #endif
            }
            .padding(12)
            if let status = model.sessionLoadStatus {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(status).font(.caption).foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12).padding(.bottom, 8)
                .accessibilityIdentifier("session-loading-status")
            }
            if (model.showingActivity || model.showingChatsSidebar) && Flavor.studioConfigured && machineFilter.showsPeer,
               let problem = StudioClient.shared.directoryError {
                Label(ComputerNames.shared.displayName(for: Flavor.otherComputer, fallback: Flavor.otherComputer) + " offline · Last known threads", systemImage: "wifi.slash")
                    .font(.caption).foregroundStyle(.secondary).help(problem).padding(.bottom, 6)
            }
            sidebarColumn
                .modifier(ChatDirectoryRefresh(visible: Flavor.studioConfigured))
        }.modifier(ThemedSidebar(background: themeBackground)))
    }

    private var alternateDetail: some View {
            Group {
            if RuntimeClient.usesDaemon, !RuntimeClient.shared.connected {
                if RuntimeClient.shared.problem == nil, let status = model.sessionLoadStatus {
                    VStack(spacing: 12) {
                        ProgressView()
                        Text(status).foregroundStyle(.secondary)
                    }
                } else {
                    ContentUnavailableView {
                        Label("Background service unavailable",systemImage:"network.slash")
                    } description: {
                        Text(RuntimeClient.shared.problem ?? "Connecting to Chatterbox’s background service…")
                    }
                }
            } else if model.showingSettings {
                SettingsPage()
            } else if model.showingArchive {
                ArchivedThreadsView(search: $archiveSearch) { AnyView(threadMenu($0)) }
            } else if model.showingAgentBrowser {
                ZStack(alignment: .bottomTrailing) {
                    AgentBrowserView(
                        activeSessionID: model.selected?.id,
                        activeSessionTitle: model.selected?.title,
                        sessionTitleLookup: { id in
                            model.session(id: id)?.title
                        },
                        defaultProjectFolder: model.selected?.record.projectFolder,
                        defaultStudioID: model.selected?.record.studioID,
                        availableProjects: model.sidebarProjects.compactMap { session in
                            session.record.projectFolder.map { (name: session.projectName, folder: $0) }
                        },
                        availableStudios: []
                    ) { model.showingAgentBrowser = false }
                    if let session = model.selected {
                        FloatingChat(session: session, storageKey: "agentBrowserFloatingChatCollapsed") {
                            model.showingAgentBrowser = false
                        }
                        .padding(16)
                    }
                }
            } else if let folder = model.issueBoardFolder {
                IssueBoardView(folder: folder)
            } else if let page = model.webPage {
                // A website pin: the page takes the chat's place, and the chat floats over it.
                ZStack(alignment: .bottomTrailing) {
                    WebPaneView(page: page) { model.webPage = nil }
                    if let session = model.selected {
                        FloatingChat(session: session) { model.webPage = nil }
                            .padding(16)
                    }
                }
            } else if let session = model.selected {
                ChatView(session: session)
                    .id(session.id)
            } else if let status = model.sessionLoadStatus {
                VStack(spacing: 12) {
                    ProgressView()
                    Text(status).foregroundStyle(.secondary)
                }
            } else if model.showingAgentsSidebar {
                ContentUnavailableView {
                    Label("No Agent Selected", systemImage: "person.2")
                } description: {
                    Text("Pick an Agent from the sidebar, or create one with +.")
                }
            } else {
                Text("No session selected").foregroundStyle(.secondary)
            }
            }
            .modifier(ThemedDetail(background: themeBackground))

    }

    /// The chat showing in the main window, once the switch to it has begun.
    private var displayedChatID: UUID? {
        mainChatID == nil ? nil : (chatSwitch.initialized ? chatSwitch.displayedID : model.selectedID)
    }

    /// The showing chat beside the window's sidebar (the sidebar stays built across switches;
    /// before, each switch rebuilt it with the chat). Keeping recent chats built as well, hidden,
    /// measured slower: SwiftUI re-measured and rebuilt them on every switch.
    @ViewBuilder private var mainDetail: some View {
        if showingPeerChat {
            StudioWorkspace(client: .shared, newChat: { model.askNewChat() }, embedded: true) {
                StudioClient.shared.leave()
                model.showView(.chats)
            }
        } else if let id = displayedChatID, let session = model.session(id: id) {
            ChatView(session: session, mainWindow: true).id(session.id)
        } else {
            alternateDetail
        }
    }

    private var showingPeerChat: Bool {
        StudioClient.shared.active && StudioClient.shared.inChats &&
        (model.showingActivity || model.showingHubs || model.showingChatsSidebar || model.showingAgentsSidebar) &&
        model.selectedID == nil && !model.showingArchive && !model.showingSettings && !model.showingHome &&
        !model.showingAgentBrowser && !model.showingAutomations && !model.showingCommandCenter && model.webPage == nil
    }

    private var mainChatID: UUID? {
        guard !model.showingArchive, !model.showingAgentBrowser, !model.showingAutomations, !model.showingCommandCenter, !model.showingHome, !model.showingSettings, model.webPage == nil, let session = model.selected else { return nil }
        return session.id
    }

    private var columnRoot: some View {
        Group {
            if model.showingSettings {
                // Settings takes the whole window: its pages are listed where the chats were.
                SettingsPage()
            } else if model.showingAutomations {
                AutomationsCenter()
            } else if model.showingCommandCenter {
                CommandCenterView(layout: commandCenter)
            } else if model.showingHome {
                ChatHomeView(newStudio: { beginNewStudio() }) { AnyView(threadMenu($0)) }
            } else {
                // One sidebar for the window, kept across switches.
                ChatColumns(sidebar: sidebarPane, chat: AnyView(mainDetail), inspectorReserve: mainInspector)
                    .onPreferenceChange(MainInspectorKey.self) { mainInspector = $0 }
            }
        }
        .environment(\.chatSwitchCoordinator, chatSwitch)
        .environment(\.chatToolbarBridge, chatToolbar)
        .task(id: mainChatID) { await chatSwitch.show(mainChatID, reduceMotion: reduceMotion, waitForMount: true) }
        // The window's toolbar and title are AppKit's (WindowToolbar.swift): SwiftUI rebuilt
        // every toolbar item each time a chat switch replaced the chat view.
        .background { WindowToolbarShortcuts(bridge: chatToolbar) }
    }

    private var toolbarReader: some View {
        ChatWindowReader { window in
            model.mainChatWindow = window
            if windowToolbarOwner == nil {
                windowToolbarOwner = WindowToolbar(model: model, bridge: chatToolbar)
            }
            windowToolbarOwner?.install(in: window)
        }
    }

    private var splitView: some View {
        @Bindable var model = model
        return AnyView(columnRoot)
        .modifier(ThemedWindow(scheme: themeScheme, background: themeBackground, highlight: themeHighlight))
        .frame(minWidth: 640, minHeight: 520)
        .background(toolbarReader)
        .onChange(of: themeBackground) { windowToolbarOwner?.applyTheme() }
        .onAppear { model.revealMainChatWindow = { openWindow(id: "main") } }
        // What changed, once after an update brings new lines (Shared/Changelog.swift).
        .whatsNewNote(seeAll: {
            AppPreferences.defaults.set(SettingsView.Page.whatsNew.rawValue, forKey: "settingsPage")
            model.showingSettings = true
        })
        .sheet(isPresented: $model.showingCloneFromGitHub) { CloneFromGitHubView() }
        .sheet(isPresented: $model.showingNewProject) { NewProjectSheet().environment(model) }

        .sheet(item: $model.pinSheet) { AddPinSheet(request: $0) }
        .sheet(item: $sidequestFrom) { parent in
            SidequestForm(agent: sidequestBackend.label, from: parent.record.backend.label, task: $sidequestTask) {
                model.newSidequest(of: parent, task: sidequestTask, backend: sidequestBackend)
                sidequestFrom = nil
            }
        }
        .sheet(item: $movingToSpace) { session in
            MoveToSpaceSheet(session: session).environment(model)
        }
        .sheet(item: $model.feedbackShot) { shot in
            let window = (NSApp.mainWindow ?? NSApp.keyWindow)?.contentLayoutRect.size ?? NSSize(width: 1200, height: 800)
            ImageReviewView(attachment: shot, feedback: true) { text, files in model.placeFeedback(text: text, attachments: files) }
                .frame(width: max(900, window.width - 40), height: max(600, window.height - 40))
        }
        .sheet(item: $workFrom) { front in
            WorkThreadForm(front: front) { workFrom = nil }.environment(model)
        }
        .sheet(item: $errandFrom) { parent in
            PCErrandForm(task: $errandTask, files: $errandFiles, agent: $errandAgent) {
                model.newPCErrand(of: parent, task: errandTask, files: errandFiles.map(\.path), backend: errandAgent)
                errandFrom = nil
            }
        }
        .sheet(item: $toolsFor) { project in
            if let folder = project.record.projectFolder {
                ToolsSheet.project(folder, name: project.projectName).environment(model)
            }
        }
        .sheet(item: $automationsFor) { project in
            if let folder = project.record.projectFolder {
                AutomationsSheet(projectFolder: folder, projectName: project.projectName).environment(model)
            }
        }
        .sheet(isPresented: Binding(get: { model.editingStudioInstructions != nil },
                                    set: { if !$0 { model.editingStudioInstructions = nil } })) {
            if let studio = model.studio(model.editingStudioInstructions) {
                StudioInstructionsSheet(studio: studio).environment(model)
            }
        }
        .sheet(isPresented: Binding(get: { model.editingStudioTools != nil },
                                    set: { if !$0 { model.editingStudioTools = nil } })) {
            if let studio = model.studio(model.editingStudioTools) {
                ToolsSheet.studio(studio).environment(model)
            }
        }
        .modifier(WorktreeAlerts(parent: $worktreeParent, name: $worktreeName, removing: $removingWorktree, error: $worktreeError))
        .alert("Couldn't make it a project", isPresented: Binding(get: { promotionProblem != nil }, set: { if !$0 { promotionProblem = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(promotionProblem ?? "") }
        .alert("Rename Session", isPresented: Binding(get: { renamingChat != nil }, set: { if !$0 { renamingChat = nil } })) {
            TextField("Title", text: $chatTitle)
            Button("Rename") {
                guard let chat = renamingChat else { return }
                chat.setTitle(chatTitle)
                // A project's row shows the project's name, not the chat title, so renaming
                // only the title looked like it did nothing. One chat per folder: rename both.
                if chat.record.projectFolder != nil { chat.setProjectNickname(chatTitle) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            if renamingChat?.record.projectFolder != nil {
                Text("Also renames the project in the sidebar and toolbar. The folder itself isn't renamed.")
            }
        }
        .modifier(StudioCreationAlerts(naming: $namingStudio, name: $studioName, source: $studioFromChat, destination: studioDestinationID))
        .alert("Rename Studio", isPresented: Binding(get: { renamingStudio != nil }, set: { if !$0 { renamingStudio = nil } })) {
            TextField("Name", text: $studioName)
            Button("Rename") { if let studio = renamingStudio { model.renameStudio(studio.id, to: studioName) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The folder itself isn't renamed.")
        }
        .alert("Rename Project", isPresented: Binding(get: { renamingProject != nil }, set: { if !$0 { renamingProject = nil } })) {
            TextField("Name", text: $projectNickname)
            Button("Rename") { renamingProject?.setProjectNickname(projectNickname) }
            if renamingProject?.record.projectNickname != nil {
                Button("Use Folder Name") { renamingProject?.setProjectNickname("") }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Shown in the sidebar and toolbar. The folder itself isn't renamed.")
        }
        .background {
            Color.clear.sheet(isPresented: Binding(get: { ChatCommands.shared.showingQuickSwitcher },
                                                   set: { ChatCommands.shared.showingQuickSwitcher = $0 })) {
                QuickSwitcher().environment(model)
            }
        }
        .alert("New Tag", isPresented: Binding(get: { taggingSession != nil }, set: { if !$0 { taggingSession = nil } })) {
            TextField("Tag name", text: $newTag)
            Button("Add") {
                let tag = newTag.trimmingCharacters(in: .whitespacesAndNewlines)
                if !tag.isEmpty, let session = taggingSession, !session.tags.contains(where: { $0.caseInsensitiveCompare(tag) == .orderedSame }) {
                    session.toggleTag(tag)
                }
                newTag = ""
            }
            Button("Cancel", role: .cancel) { newTag = "" }
        } message: {
            Text("Tags show as pills under the session or project name.")
        }
        .sheet(isPresented: $showingNewChatCategory, onDismiss: { categorizingSession = nil }) {
            ChatCategoryEditorSheet(
                defaultColorHex: ChatCategory.defaultPalette[model.orderedChatCategories.count % ChatCategory.defaultPalette.count]
            ) { name, colorHex in
                if let created = model.createChatCategory(name: name, colorHex: colorHex),
                   let session = categorizingSession {
                    model.setChatCategory(session, to: created.id)
                }
            }
        }
        .sheet(item: $editingChatCategory) { category in
            ChatCategoryEditorSheet(editing: category) { name, colorHex in
                model.renameChatCategory(category.id, to: name)
                model.recolorChatCategory(category.id, to: colorHex)
            }
        }
        .confirmationDialog("Delete \u{201C}\(pendingDelete?.title ?? "")\u{201D}?",
                            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
                            presenting: pendingDelete) { session in
            Button("Delete Session", role: .destructive) { model.delete(session) }
            Button("Archive Instead") { model.archive(session) }
        } message: { _ in
            Text("The conversation and its attachments are removed permanently. Archiving keeps them out of the way instead.")
        }
        // Git status for every project folder (branch, sync, drift from main): when the
        // projects arrive from the background service or change, and every 10 minutes.
        .task(id: projectFoldersKey) {
            while !Task.isCancelled {
                await model.refreshProjectRepos()
                try? await Task.sleep(for: .seconds(600))
            }
        }
        .task { Attention.shared.start(model: model) }
        .onChange(of: showingPeerChat) { _, showing in
            if !showing && StudioClient.shared.inChats { StudioClient.shared.leave() }
        }
        .onChange(of: model.selectedID) { _, id in
            Diagnostics.signposts.emitEvent("Chat picked")
            // Picking a chat leaves Settings.
            model.showingSettings = false
            if let session = model.selected, Attention.shared.isWatching(session) { Attention.shared.markSeen(id) }
            // A chat you open (like a new one) never hides behind the search or tag filter.
            if let session = model.selected, !model.chatterboxFamilyIDs.contains(session.id), !isShown(session) {
                searchText = ""
                setSidebarTagFilter("")
            }
        }
    }
}

extension ContentView {
    private var sidebarTagFilter: String { model.showingChatsSidebar ? chatTagFilter : tagFilter }

    private func setSidebarTagFilter(_ value: String) {
        if model.showingChatsSidebar { chatTagFilter = value } else { tagFilter = value }
    }

    /// The active tags, ignoring any no chat has anymore.
    private var activeTags: [String] {
        let picked = sidebarTagFilter.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        return model.allTags.filter { tag in picked.contains { $0.caseInsensitiveCompare(tag) == .orderedSame } }
    }
    private var activeTag: String? { activeTags.isEmpty ? nil : activeTags.joined(separator: ", ") }

    private func isActive(_ tag: String) -> Bool { activeTags.contains(tag) }

    private func toggleTag(_ tag: String) {
        var tags = activeTags
        if let index = tags.firstIndex(of: tag) { tags.remove(at: index) } else { tags.append(tag) }
        setSidebarTagFilter(tags.joined(separator: ","))
    }

    /// Every tag as a pill: tap to show only projects with it (several: any of them).
    private var tagPills: some View {
        FlowLayout(spacing: 5) {
            ForEach(model.allTags, id: \.self) { tag in
                let on = isActive(tag)
                let color = TagPills.color(for: tag)
                Button { withAnimation(.easeOut(duration: 0.15)) { toggleTag(tag) } } label: {
                    Text(tag)
                        .font(.system(size: 11, weight: .medium))
                        .lineLimit(1)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .foregroundStyle(on ? Color.white : color)
                        .background(Capsule().fill(on ? color : color.opacity(0.14)))
                        .overlay(Capsule().strokeBorder(color.opacity(on ? 0 : 0.35)))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .help(on ? "Stop filtering by \(tag)" : "Show \(model.showingChatsSidebar ? "chats" : "projects") tagged \(tag)")
                .accessibilityLabel(tag)
                .accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
            }
            if !activeTags.isEmpty {
                Button("Clear") { withAnimation(.easeOut(duration: 0.15)) { setSidebarTagFilter("") } }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6).padding(.vertical, 3)
            }
        }
        .padding(.vertical, 2)
    }

    private var projectFoldersKey: String {
        Set(model.sessions.compactMap(\.record.projectFolder)).sorted().joined(separator: "|")
    }

    private var isFiltering: Bool {
        (model.studioSidebarID == nil && activeTag != nil) || !searchText.trimmingCharacters(in: .whitespaces).isEmpty
    }

    /// Search matches every word against the chat title, project name, and tags.
    private func isShown(_ session: ChatSession) -> Bool {
        // The dock stays visible independently of search, tags and list layout.
        if model.chatterboxFamilyIDs.contains(session.id) { return false }
        if let studioID = model.studioSidebarID,
           session.record.studioID != studioID,
           model.linkedStudio(for: session.record.projectFolder)?.id != studioID { return false }
        // Nothing searched or picked: everything shows. (The checks below walk every chat, for
        // each row, on every sidebar redraw.)
        if searchText.trimmingCharacters(in: .whitespaces).isEmpty, model.studioSidebarID != nil || sidebarTagFilter.isEmpty { return true }
        if session.record.sidechatOf == nil, model.sidechats(of: session).contains(where: isShown) { return true }
        if session.record.convertedProjectFolder != nil, model.worktrees(of: session).contains(where: isShown) { return true }
        if model.studioSidebarID == nil, !activeTags.isEmpty, !session.tags.contains(where: { tag in activeTags.contains { $0.caseInsensitiveCompare(tag) == .orderedSame } }) {
            return false
        }
        let computer = model.showingChatsSidebar && Flavor.studioConfigured ? Flavor.localComputer : ""
        let text = ([session.title, session.projectName, model.studio(for: session)?.name ?? "", computer] + session.tags).joined(separator: " ")
        return matchesSearch(text)
    }

    private func matchesSearch(_ text: String) -> Bool {
        searchText.split(whereSeparator: \.isWhitespace).allSatisfy { text.localizedStandardContains($0) }
    }

    /// A Studio shows while any of its chats do, or, with no tag filter, when it has none yet.
    private func isShown(_ studio: Studio) -> Bool {
        let chats = model.chats(in: studio)
        if chats.contains(where: isShown) { return true }
        return activeTag == nil && chats.isEmpty && matchesSearch(studio.name)
    }

    private func beginNewStudio(from session: ChatSession? = nil, destination: UUID? = nil) {
        studioDestinationID = destination
        studioFromChat = session
        studioName = session?.record.projectFolder != nil ? (session?.projectName ?? "") : ""
        namingStudio = true
    }

    /// A Studio as a group that opens to show its chats.
    private func studioGroup(_ studio: Studio, numbers: [UUID: Int]) -> some View {
        let linked = model.linkedProjects(for: studio)
        let chats = model.chats(in: studio)
        let expanded = Binding(get: { isFiltering || studio.collapsed != true },
                               set: { model.setStudio(studio.id, collapsed: !$0) })
        return DisclosureGroup(isExpanded: expanded) {
            if sidebarCards {
                cardGrid(linked.filter(isShown) + chats.flatMap(cardFamily))
                    .environment(\.inStudioList, true)
                    .dropDestination(for: String.self) { ids, _ in drop(ids, into: studio) }
            } else {
                ForEach(linked.filter(isShown) + chats.filter(isShown)) { session in
                    // Dropping onto a chat in the Studio moves the dragged one in too.
                    familyCard(session)
                        .environment(\.inStudioList, true)
                        .dropDestination(for: String.self) { ids, _ in drop(ids, into: studio) }
                }
            }
            if chats.isEmpty {
                Button { model.askNewChat(in: studio) } label: {
                    Label("New Chat", systemImage: "square.and.pencil").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        } label: {
            StudioRow(studio: studio, chats: chats, collapsed: !expanded.wrappedValue,
                      isDropTarget: dropStudio == studio.id,
                      onNewChat: { model.askNewChat(in: studio) })
                .contentShape(Rectangle())
                .onTapGesture { expanded.wrappedValue.toggle() }
                // Drop a chat here to move it in.
                .dropDestination(for: String.self) { ids, _ in
                    drop(ids, into: studio)
                } isTargeted: { over in
                    if over { dropStudio = studio.id } else if dropStudio == studio.id { dropStudio = nil }
                }
                .contextMenu {
                    Button("New Claude Session") { model.askNewChat(in: studio, backend: .claude) }
                    Button("New Codex Session") { model.askNewChat(in: studio, backend: .codex) }
                    Divider()
                    Button("Studio Instructions\u{2026}") { model.editingStudioInstructions = studio.id }
                    Button("Tools\u{2026}") { model.editingStudioTools = studio.id }
                    Button("Edit design.md") { studio.ensureDesignFile(); openForEditing(studio.designFile) }
                    Button("Rename Studio\u{2026}") {
                        studioName = studio.name
                        renamingStudio = studio
                    }
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: studio.folder)]) }
                    Button("Open Terminal Here") { model.openTerminal(at: studio.folder) }
                    Divider()
                    Button("Archive Studio") { model.archiveStudio(studio.id) }
                }
                .help(studio.folder)
        }
    }

    /// A message's first lines without Markdown marks, for a one-glance preview.
    static func plainPreview(_ text: String) -> String {
        text.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "`", with: "")
            .replacingOccurrences(of: #"\[([^\]]+)\]\([^)]+\)"#, with: "$1", options: .regularExpression)
            .replacingOccurrences(of: #"(?m)^\s*(#+|[-*])\s+"#, with: "", options: .regularExpression)
            .split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.joined(separator: " ")
    }

    /// Moves dragged chats into a Studio. Project chats stay with their projects.
    private func drop(_ ids: [String], into studio: Studio) -> Bool {
        dropStudio = nil
        let moved = ids.compactMap(UUID.init(uuidString:))
            .compactMap { model.session(id: $0) }
            .filter { $0.record.projectFolder == nil && $0.record.studioID != studio.id }
        for session in moved { model.move(session, to: studio) }
        return !moved.isEmpty
    }

    /// Projects, Chats and Studio sessions each keep their own sort and activity filter.
    /// Studio sessions have no tag filter: the tags are the Projects and Chats one.
    private func tagFilterMenu(_ section: SidebarSection) -> some View {
        let sort = section == .studios ? $studioSort : section == .chats ? $chatSort : $projectSort
        let activity = section == .studios ? $studioActivity : section == .chats ? $chatActivity : $projectActivity
        let all = section == .studios ? "All Sessions" : section == .chats ? "All Chats" : "All Projects"
        return Menu {
            if section == .chats && Flavor.studioConfigured {
                Picker("Machine", selection: machineFilter.binding) {
                    Text("All machines").tag(MacMachineFilter.allMachines)
                    ForEach(MacMachineFilter.computers, id: \.self) { name in
                        HStack { ComputerIcon(name); Text(ComputerNames.shared.displayName(for: name, fallback: name)) }.tag(name)
                    }
                }.pickerStyle(.inline)
                Divider()
            }
            Picker("Sort By", selection: sort) {
                ForEach(ProjectSort.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .pickerStyle(.inline)
            Picker("Activity", selection: activity) {
                ForEach(ProjectActivity.allCases, id: \.self) { Text($0 == .all ? all : $0.label).tag($0) }
            }
            .pickerStyle(.inline)
            if section == .chats {
                Section("Categories") {
                    Toggle("Group by Category", isOn: $groupChatsByCategory)
                    Button("New Category\u{2026}") { showingNewChatCategory = true }
                }
            }
            if section != .studios {
                Section("Tags") {
                    Button("All Tags") { setSidebarTagFilter("") }
                    ForEach(model.allTags, id: \.self) { tag in
                        Toggle(tag, isOn: Binding(get: { isActive(tag) }, set: { _ in toggleTag(tag) }))
                    }
                    Divider()
                    Toggle("Show Tag Pills", isOn: $showsTagPills)
                }
            }
        } label: {
            Image(systemName: (section == .studios || activeTag == nil) && activity.wrappedValue == .all && (section != .chats || computerFilter.isEmpty)
                  ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(section == .studios ? "Sort and filter sessions" : section == .chats ? "Sort and filter chats" : "Sort and filter projects")
        .accessibilityLabel(section == .studios ? "Sort and Filter Sessions" : "Sort and Filter")
    }

    private func row(_ session: ChatSession, number: Int?, card: Bool = false, expanded: Bool = false, iconOnly: Bool = false, forceList: Bool = false, draggable: Bool = true) -> some View {
        return Group {
            if !forceList && (card || sidebarCards) {
                ThreadCard(session: session, expanded: expanded, iconOnly: iconOnly, selected: model.selectedID == session.id, showsThumbnail: model.studioSidebarID != nil || model.showingHome) {
                    selectSidebarChat(session)
                }
            } else {
                SidebarRow(session: session, shortcut: nil)
                    // Settings → Appearance → Sidebar: room between rows.
                    .padding(.vertical, sidebarRowSpacing / 2 + (model.showingChatsSidebar ? 6 : 0))
            }
        }
            .contentShape(Rectangle())
            .onTapGesture { selectSidebarChat(session) }
            // Drag onto a Studio to move the chat in. Project chats stay put.
            .modifier(ChatDrag(id: draggable && session.record.projectFolder == nil ? session.id : nil))
            .listRowBackground(
                // The open chat: a quiet accent tint. Waiting on you: the leading bar (SessionMarks).
                RoundedRectangle(cornerRadius: 8)
                    .fill(model.selectedID == session.id ? SessionMarks.selectedFill : Color.clear)
                    .needsYouBar(session.isWaitingOnYou)
                    .padding(.horizontal, 10)
            )
            .contextMenu { threadMenu(session) }
    }

    /// A thread's right-click menu: the sidebar's, and the Studios page's cards and rows.
    /// Make Project: choose (or create) the folder; the service moves the chat into it, keeping
    /// its history, as the phone's Make Project does.
    func makeProject(_ session: ChatSession) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Make Project"
        panel.message = "Choose the folder for \u{201C}\(session.title)\u{201D} to work in, or create a new one."
        guard panel.runModal() == .OK, let folder = panel.url?.path else { return }
        Task {
            do { try await model.promote(session, toProjectAt: folder) }
            catch { promotionProblem = error.localizedDescription }
        }
    }

    @ViewBuilder func threadMenu(_ session: ChatSession) -> some View {
        if model.canPinThread(session), session.record.archivedAt == nil,
           !model.chatterboxFamilyIDs.contains(session.id) || model.isPinnedThread(session) {
            Button(model.isPinnedThread(session) ? "Unpin" : "Pin to Top",
                   systemImage: model.isPinnedThread(session) ? "pin.slash" : "pin") {
                model.togglePinnedThread(session)
            }
            Divider()
        }
        Button("Rename Session\u{2026}", systemImage: "pencil") {
            // Start from the name the row shows.
            chatTitle = session.record.projectFolder != nil ? session.projectName : session.title
            renamingChat = session
        }
        RestartThreadControl(session: session)
        if session.record.archivedAt == nil, session.record.agentID == nil, session.record.sidechatOf == nil, session.record.worktreeOf == nil,
           !model.activeHubs.filter({ $0.kind == .vertical }).isEmpty {
            Button("Move to Space\u{2026}", systemImage: "arrow.right.square") { movingToSpace = session }
                .disabled(session.isRunning)
        }
        if session.record.projectFolder == nil, session.hasMessages {
            Button("Fork Session", systemImage: "arrow.triangle.branch") { model.fork(session) }
                .disabled(!model.canFork(session))
        }
        if let folder = session.record.projectFolder {
            if session.record.worktreeOf == nil {
                Button("New Worktree\u{2026}", systemImage: "arrow.triangle.branch") { worktreeName = ""; worktreeParent = session }
            } else {
                Button("Remove Worktree\u{2026}", systemImage: "trash") { removingWorktree = session }
            }
            if session.record.worktreeOf == nil, session.record.sidechatOf == nil {
                Button("Automations\u{2026}", systemImage: "clock.arrow.circlepath") { automationsFor = session }
                Button("Tools\u{2026}", systemImage: "wrench.and.screwdriver") { toolsFor = session }
            }
            Button("Rename Project\u{2026}", systemImage: "pencil") {
                projectNickname = session.projectName
                renamingProject = session
            }
            Button("Set Project Icon\u{2026}", systemImage: "photo") { ProjectIcons.shared.choose(for: folder) }
            if ProjectIcons.shared.hasCustom(folder) {
                Button("Remove Project Icon", systemImage: "photo.badge.minus") { ProjectIcons.shared.remove(for: folder) }
            }
            Divider()
            Button("Show in Finder", systemImage: "folder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: folder)]) }
            Button("Unbind from Folder", systemImage: "folder.badge.minus") { session.unbindProject() }
            Divider()
        }
        if session.isStandaloneChat {
            Menu("Category", systemImage: "folder") {
                Button { model.setChatCategory(session, to: nil) } label: {
                    if session.record.chatCategoryID == nil {
                        Label("Uncategorized", systemImage: "checkmark")
                    } else {
                        Text("Uncategorized")
                    }
                }
                if !model.orderedChatCategories.isEmpty {
                    Divider()
                    ForEach(model.orderedChatCategories) { cat in
                        Button { model.setChatCategory(session, to: cat.id) } label: {
                            if session.record.chatCategoryID == cat.id {
                                Label(cat.name, systemImage: "checkmark")
                            } else {
                                Text(cat.name)
                            }
                        }
                    }
                }
                Divider()
                Button("New Category\u{2026}", systemImage: "plus") {
                    categorizingSession = session
                    showingNewChatCategory = true
                }
            }
        }
        Menu("Tags", systemImage: "tag") {
            ForEach(model.allTags, id: \.self) { tag in
                Toggle(tag, isOn: Binding(get: { session.tags.contains { $0.caseInsensitiveCompare(tag) == .orderedSame } }, set: { _ in session.toggleTag(tag) }))
            }
            if !model.allTags.isEmpty { Divider() }
            Button("New Tag\u{2026}", systemImage: "plus") { newTag = ""; taggingSession = session }
        }
        if session.record.archivedAt == nil {
            NewSidechatControl(parent: session)
            if !session.isSidequest, !session.isWorkThread, session.record.automationID == nil {
                Button("Start a Work Thread\u{2026}", systemImage: "arrow.turn.down.right") { workFrom = session }
            }
            ThreadTaskMenu(session: session)
            if !session.isSidequest {
                Menu("Sidequest to\u{2026}", systemImage: "point.topleft.down.to.point.bottomright.curvepath") {
                    ForEach(Backend.allCases.filter { $0 != session.record.backend }) { backend in
                        Button(backend.label) {
                            sidequestBackend = backend
                            sidequestTask = ""
                            sidequestFrom = session
                        }
                    }
                }
            }
            if !session.record.isMainChatterboxThread {
                Button(session.record.automationID != nil ? "End Automation Thread" : session.record.sidechatOf != nil ? "End Sidechat" : "Archive Session",
                       systemImage: "archivebox") {
                    model.archive(session)
                }
            }
        } else {
            Button("Unarchive Session", systemImage: "tray.and.arrow.up") { model.unarchive(session) }
        }
        if !session.record.isMainChatterboxThread {
            Divider()
            Button(role: .destructive) { pendingDelete = session } label: {
                Label("Delete Session\u{2026}", systemImage: "trash")
            }
        }
    }
}
enum SidebarSection: Int, CaseIterable {
    case projects, studios, chats

    var title: String { ["Projects", "Studios", "Chats"][rawValue] }
    var icon: String { ["folder", "paintpalette", "bubble.left.and.bubble.right"][rawValue] }
}

extension ContentView {
    /// Activity and global pins precede the selected page's independently scrolling sessions.
    /// A collapsed Studio or Chats page moves to the dock beside Archived; Projects stays open.
    /// In a Studio: the Studios down the left, then the open Studio's sessions. Elsewhere,
    /// one column.
    @ViewBuilder var sidebarColumn: some View {
        if model.showingHubs {
            HubsSidebarView(search: searchText, clearSearch: { searchText = "" }, menu: { AnyView(threadMenu($0)) }, onDeleteSession: { pendingDelete = $0 })
        } else if model.showingStudiosSidebar {
            HStack(spacing: 0) {
                StudioRail(newStudio: { beginNewStudio() }, rename: { studio in studioName = studio.name; renamingStudio = studio }).frame(width: ChatColumns.studioRailWidth)
                Divider()
                sidebarSessions
            }
        } else {
            sidebarSessions
        }
    }

    private var sidebarSessions: some View {
        VStack(spacing: 0) {
            if model.showingActivity {
                ActivitySidebar(search: searchText, cards: activityCards, hideDockedChatterbox: true) { AnyView(threadMenu($0)) }
            } else if model.showingAgentsSidebar {
                AgentsSidebar(search: searchText) { AnyView(threadMenu($0)) }
            } else {
                // Activity first: what's working and what's new, above the sessions.
                SidebarActivityStrip(
                    showsEmptyState: model.showingChatsSidebar,
                    hideDockedChatterbox: true
                ).padding(.horizontal, 12).padding(.bottom, 6)
                    #if DEBUG
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { SidebarDebug.activity = $0 }
                    #endif
                GeometryReader { geometry in
                    VStack(spacing: 0) {
                        if !visiblePinnedThreads.isEmpty {
                            // Pinned threads get more room as cards than as rows.
                            pinnedSection(maxHeight: pinnedLayout == "list" ? min(240, geometry.size.height * 0.4) : min(460, geometry.size.height * 0.55))
                        }
                        GeometryReader { remaining in
                            sectionStack(height: remaining.size.height)
                        }
                    }
                }
            }
            ChatterboxProjectDock(menu: { AnyView(threadMenu($0)) }, onDelete: { pendingDelete = $0 })
            sidebarDock
        }
    }

    private var weights: [Double] {
        let parsed = sectionWeights.split(separator: ",").compactMap { Double($0) }
        return parsed.count == 3 && parsed.allSatisfy({ $0 > 0 }) ? parsed : [1, 1, 1]
    }

    private func isCollapsed(_ section: SidebarSection) -> Bool {
        switch section {
        case .projects: false
        case .studios: studiosCollapsed
        case .chats: chatsCollapsed
        }
    }

    private func setCollapsed(_ section: SidebarSection, _ value: Bool) {
        withAnimation(.smooth(duration: 0.25)) {
            switch section {
            case .projects: break
            case .studios: studiosCollapsed = value
            case .chats: chatsCollapsed = value
            }
        }
    }

    /// Searching shows every section, so nothing that matches is hidden in the dock.
    private var shownSections: [SidebarSection] {
        [model.showingStudiosSidebar ? .studios : model.showingChatsSidebar ? .chats : .projects]
    }

    private static let headerHeight: CGFloat = 26
    private static let dividerHeight: CGFloat = 7
    private static let minimumList: CGFloat = 44

    @ViewBuilder
    private func sectionStack(height: CGFloat) -> some View {
        let shown = shownSections
        let open = shown.filter { isFiltering || !isCollapsed($0) }
        let chrome = CGFloat(shown.count) * Self.headerHeight + CGFloat(max(0, shown.count - 1)) * Self.dividerHeight
        let space = max(0, height - chrome)
        let total = open.map { weights[$0.rawValue] }.reduce(0, +)
        VStack(spacing: 0) {
            ForEach(Array(shown.enumerated()), id: \.element) { index, section in
                if index > 0 {
                    divider(above: shown[index - 1], below: section, space: space, open: open)
                }
                sectionHeader(section)
                if open.contains(section) {
                    sectionList(section)
                        .frame(height: total > 0 ? space * weights[section.rawValue] / total : 0)
                }
            }
            Spacer(minLength: 0)
        }
    }

    // MARK: Headers

    private func sectionHeader(_ section: SidebarSection) -> some View {
        let collapsed = !isFiltering && isCollapsed(section)
        return HStack(spacing: 6) {
            if section == .projects {
                Text("Projects")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityAddTraits(.isHeader)
            } else {
                Button { setCollapsed(section, !collapsed) } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .bold))
                            .rotationEffect(.degrees(collapsed ? 0 : 90))
                        Text(section == .studios ? model.sidebarStudio?.name ?? "Studio" : section.title).font(.subheadline.weight(.semibold))
                        if collapsed { Text("\(count(of: section))").font(.caption).foregroundStyle(.tertiary) }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help(collapsed ? "Show \(section.title)" : "Collapse \(section.title)\(section == .projects ? "" : " to the bottom")")
                .accessibilityLabel(section.title)
                .accessibilityValue(collapsed ? "Collapsed" : "Expanded")
                .accessibilityHint(collapsed ? "Shows the section" : "Collapses the section")
            }
            Spacer()
            DesktopOverviewControls(compact: true)
                #if DEBUG
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { SidebarDebug.viewToggle = $0 }
                #endif
            switch section {
            case .projects:
                tagFilterMenu(.projects)
                Menu {
                    Button("New Project\u{2026}") { model.showingNewProject = true }
                    Button("Open Project\u{2026}") { model.chooseAndOpenProject() }
                    Button("New Project from GitHub\u{2026}") { model.showingCloneFromGitHub = true }
                } label: { Image(systemName: "plus") } primaryAction: {
                    model.showingNewProject = true
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("New project (hold for Open Project or GitHub)")
                .accessibilityLabel("New Project")
            case .studios:
                tagFilterMenu(.studios)
                if let studio = model.sidebarStudio {
                    Button { model.askNewChat(in: studio) } label: { Image(systemName: "plus") }
                        .buttonStyle(.borderless).help("New session in \(studio.name)").accessibilityLabel("New Studio Session")
                }
            case .chats:
                tagFilterMenu(.chats)
                Button { showingNewChatCategory = true } label: { Image(systemName: "folder.badge.plus") }
                    .buttonStyle(.borderless).help("New Chat Category").accessibilityLabel("New Chat Category")
                Button { model.askNewChat() } label: { Image(systemName: "square.and.pencil") }
                    .buttonStyle(.borderless).help("New Chat").accessibilityLabel("New Chat")
            }
        }
        .padding(.horizontal, 14)
        .frame(height: Self.headerHeight)
        #if DEBUG
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { SidebarDebug.headers[section.title] = $0 }
        #endif
    }

    private func count(of section: SidebarSection) -> Int {
        switch section {
        case .projects: model.sidebarProjects.count
        case .studios: model.sidebarStudio.map { model.chats(in: $0).count } ?? 0
        case .chats: chatRoots.count + peerChats.count
        }
    }

    // MARK: Lists

    private var chatRoots: [ChatSession] {
        guard Flavor.studioConfigured else { return model.sidebarChats }
        guard computerFilter != Flavor.otherComputer else { return [] }
        let roots = model.activeSessions.filter {
            !model.chatterboxFamilyIDs.contains($0.id) && !model.hasVisibleSidechatParent($0) && $0.record.worktreeOf == nil
        }
        return model.ordered(roots, by: chatSort, name: \.title)
    }

    private var peerChats: [ThreadListing] {
        guard Flavor.studioConfigured, computerFilter != Flavor.localComputer else { return [] }
        return StudioClient.shared.directory.filter { row in
            guard row.agentID == nil else { return false }
            let tags = row.tags ?? []
            if !activeTags.isEmpty && !tags.contains(where: isActive) { return false }
            let age = Date().timeIntervalSince(row.date)
            if chatActivity == .active && age >= 7 * 86_400 { return false }
            if chatActivity == .stale && age < 14 * 86_400 { return false }
            return matchesSearch(([row.title, row.backend, row.label] + tags).joined(separator: " "))
        }
    }

    private func selectSidebarChat(_ session: ChatSession) {
        if model.showingChatsSidebar && Flavor.studioConfigured {
            model.openInCurrentSidebar(session)
            model.studioSidebarID = nil
        } else { model.selectedID = session.id }
    }

    @ViewBuilder
    private func sectionList(_ section: SidebarSection) -> some View {
        if section == .chats && groupChatsByCategory {
            let chats = pinnedFirst(chatRoots.filter(isShown).filter(chatActivity.includes))
            CategorizedChatsSidebar(
                chats: chats, peers: peerChats,
                cardMode: sidebarCards,
                isFiltering: isFiltering || chatActivity != .all || !computerFilter.isEmpty,
                onNewCategory: { showingNewChatCategory = true },
                onEditCategory: { editingChatCategory = $0 }
            ) {
                if showsTagPills, !model.allTags.isEmpty { tagPills }
            } rowContent: { session in
                if sidebarCards {
                    row(session, number: nil, card: true, draggable: false)
                } else {
                    familyRowsContent(session, draggable: false)
                }
            }
            .accessibilityLabel(section.title)
        } else if sidebarCards {
            cardSection(section)
        } else {
            listSection(section)
        }
    }

    /// A list's pinned sessions first (in their pinned order), then the rest as sorted.
    private func pinnedFirst(_ sessions: [ChatSession]) -> [ChatSession] {
        let order = model.pinnedThreadIDs
        guard !order.isEmpty else { return sessions }
        var rank: [UUID: Int] = Dictionary(minimumCapacity: order.count)
        for (index, id) in order.enumerated() {
            if rank[id] == nil { rank[id] = index }
        }
        var pinned: [ChatSession] = []
        var rest: [ChatSession] = []
        rest.reserveCapacity(sessions.count)
        for session in sessions {
            if rank[session.id] != nil { pinned.append(session) }
            else { rest.append(session) }
        }
        guard !pinned.isEmpty else { return sessions }
        pinned.sort { (rank[$0.id] ?? 0) < (rank[$1.id] ?? 0) }
        return pinned + rest
    }

    private func cardFamily(_ root: ChatSession) -> [ChatSession] {
        threadFamily(root).filter(isShown)
    }

    private func threadFamily(_ root: ChatSession) -> [ChatSession] {
        var threads = [root] + model.sidechats(of: root)
        if root.record.projectFolder != nil || root.record.convertedProjectFolder != nil {
            for branch in model.worktrees(of: root) { threads += [branch] + model.sidechats(of: branch) }
        }
        // Child chats show inside their parent's card instead of as cards of their own.
        return threads.filter { !model.showsInsideParentCard($0) }
    }

    private func cardGrid(_ threads: [ChatSession]) -> some View {
        CardRows(items: threads) { row($0, number: nil, card: true) }
    }

    /// With only Chatterbox open the dock is the project list's sole entry.
    private var showEmptyProjects: Bool {
        model.chatterboxProject == nil || isFiltering || projectActivity != .all
    }

    private func cardSection(_ section: SidebarSection) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
                switch section {
                case .projects:
                    let threads = pinnedFirst(model.sidebarProjects.filter(projectActivity.includes)).flatMap(cardFamily)
                    if showsTagPills, !model.allTags.isEmpty { tagPills }
                    cardGrid(threads)
                    if threads.isEmpty && showEmptyProjects { Text("No matching projects").font(.caption).foregroundStyle(.secondary) }
                case .chats:
                    let threads = pinnedFirst(chatRoots.filter(chatActivity.includes)).flatMap(cardFamily)
                    if showsTagPills, !model.allTags.isEmpty { tagPills }
                    let entries = MacChatEntry.merge(threads, peerChats, sort: chatSort, fixed: Set(model.pinnedThreadIDs))
                    CardRows(items: entries) { entry in
                        switch entry {
                        case .local(let chat): row(chat, number: nil, card: true)
                        case .peer(let peer): PeerChatCell(row: peer, card: true)
                        }
                    }
                    if entries.isEmpty { Text("No matching chats").font(.caption).foregroundStyle(.secondary) }
                case .studios:
                    if let studio = model.sidebarStudio {
                        let linked = model.linkedProjects(for: studio).filter(isShown).filter(studioActivity.includes)
                        let threads = linked + pinnedFirst(model.sortedChats(in: studio).filter(isShown).filter(studioActivity.includes)).flatMap(cardFamily)
                        cardGrid(threads)
                            .environment(\.inStudioList, true)
                        if threads.isEmpty { Text("No matching sessions").font(.caption).foregroundStyle(.secondary) }
                    }
                }
            }.padding(.horizontal, 10).padding(.vertical, 6)
        }.accessibilityLabel(section.title)
    }

    private func listSection(_ section: SidebarSection) -> some View {
        List {
            switch section {
            case .projects:
                let projects = pinnedFirst(model.sidebarProjects.filter(isShown).filter(projectActivity.includes))
                if showsTagPills, !model.allTags.isEmpty {
                    tagPills.listRowSeparator(.hidden)
                }
                ForEach(projects) { session in familyCard(session) }
                if projects.isEmpty && showEmptyProjects {
                    Text(isFiltering || activeTag != nil || projectActivity != .all ? "No matching projects" : "Open or create a project from the + menu.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            case .studios:
                if let studio = model.sidebarStudio {
                    let linked = model.linkedProjects(for: studio).filter(isShown).filter(studioActivity.includes)
                    let chats = linked + pinnedFirst(model.sortedChats(in: studio).filter(isShown).filter(studioActivity.includes))
                    ForEach(chats) { session in familyCard(session).environment(\.inStudioList, true) }
                    if chats.isEmpty { Text("No matching sessions").font(.caption).foregroundStyle(.secondary) }
                }
            case .chats:
                let chats = pinnedFirst(chatRoots.filter(isShown).filter(chatActivity.includes))
                if showsTagPills, !model.allTags.isEmpty { tagPills.listRowSeparator(.hidden) }
                let entries = MacChatEntry.merge(chats, peerChats, sort: chatSort, fixed: Set(model.pinnedThreadIDs))
                ForEach(entries) { entry in
                    switch entry {
                    case .local(let chat): familyCard(chat)
                    case .peer(let peer):
                        PeerChatCell(row: peer, card: false)
                            .padding(4)
                            .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10))
                            .listRowSeparator(.hidden).listRowBackground(Color.clear)
                            .listRowInsets(EdgeInsets(top: 4, leading: 10, bottom: 4, trailing: 10))
                    }
                }
                if entries.isEmpty {
                    Text(isFiltering || chatActivity != .all ? "No matching chats" : "Chats that aren't in a Hub or project.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .scrollContentBackground(.hidden)
        .accessibilityLabel(section.title)
    }

    /// A thread family in list view, as one card: the thread on top, then its Sidechats and
    /// work threads (at most three until "Show N more"), then a project's worktrees with theirs.
    private func familyCard(_ root: ChatSession, draggable: Bool = true) -> some View {
        familyRowsContent(root, draggable: draggable)
            .padding(4)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.045)))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.primary.opacity(0.09)))
            #if DEBUG
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { SidebarDebug.families[root.id] = $0 }
            #endif
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets(top: 4, leading: 10, bottom: 4, trailing: 10))
    }

    /// The rows inside a thread family (used inside `familyCard` and directly inside Chat Category cards).
    private func familyRowsContent(_ root: ChatSession, draggable: Bool = true) -> some View {
        let children = model.sidechats(of: root).filter(isShown)
        let expansion = FamilyExpansion.shared
        let visible = expansion.visible(children, of: root.id)
        let branches = root.record.worktreeOf == nil && (root.record.projectFolder != nil || root.record.convertedProjectFolder != nil)
            ? model.worktrees(of: root) : []
        return VStack(alignment: .leading, spacing: 1) {
            familyRow(root, depth: 0, draggable: draggable)
            if !children.isEmpty, expansion.collapsed.contains(root.id) {
                FamilyCollapsedLine(parent: root.id, children: children)
            } else {
            ForEach(visible.shown) { familyRow($0, depth: 1, under: root, draggable: draggable) }
            if !children.isEmpty {
                HStack(spacing: 12) {
                    if visible.hidden > 0 || expansion.ids.contains(root.id) {
                        Button { withAnimation(.smooth(duration: 0.2)) { expansion.toggle(root.id) } } label: {
                            Text(expansion.ids.contains(root.id) ? "Show less" : "Show \(visible.hidden) more")
                                .font(.caption.weight(.medium)).foregroundStyle(Color.accentColor).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(expansion.ids.contains(root.id) ? "Show fewer threads" : "Show \(visible.hidden) more threads")
                        #if DEBUG
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { SidebarDebug.familyToggles[root.id] = $0 }
                        #endif
                    }
                    // Fold the family down to its parent and a count.
                    Button { withAnimation(.smooth(duration: 0.2)) { expansion.toggleCollapsed(root.id) } } label: {
                        Text("Hide").font(.caption.weight(.medium)).foregroundStyle(.secondary).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Collapse this session's sidechats and sidequests")
                    .accessibilityLabel("Hide \(children.count) threads")
                    #if DEBUG
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { SidebarDebug.familyHide[root.id] = $0 }
                    #endif
                    Spacer(minLength: 0)
                }
                .padding(.leading, 46).padding(.vertical, 3)
            }
            }
            ForEach(branches) { branch in
                familyRow(branch, depth: 1, under: root)
                ForEach(model.sidechats(of: branch).filter(isShown)) { familyRow($0, depth: 2, under: branch) }
            }
        }
    }

    /// One thread's row inside a family card; children indented, smaller, with their kind's mark.
    private func familyRow(_ session: ChatSession, depth: Int, under parent: ChatSession? = nil, draggable: Bool = true) -> some View {
        SidebarRow(session: session, shortcut: nil, compact: depth > 0, parentTags: parent?.tags ?? [])
            .padding(.vertical, depth > 0 ? 3 : sidebarRowSpacing / 2 + 3)
            .padding(.horizontal, 6)
            .padding(.leading, CGFloat(depth) * 20)
            .overlay(alignment: .leading) {
                if depth > 0 {
                    Image(systemName: session.record.worktreeOf != nil ? "arrow.triangle.branch"
                          : session.record.workOf != nil ? "arrow.turn.down.right"
                          : session.isSidequest ? "point.topleft.down.to.point.bottomright.curvepath"
                          : "bubble.left.and.bubble.right")
                        .font(.system(size: 9, weight: .semibold)).foregroundStyle(.tertiary)
                        .padding(.leading, CGFloat(depth) * 20 - 13)
                }
            }
            .background(
                // The open chat: a quiet accent tint. Waiting on you: the leading bar (SessionMarks).
                RoundedRectangle(cornerRadius: 7)
                    .fill(model.selectedID == session.id ? SessionMarks.selectedFill : Color.clear)
                    .needsYouBar(session.isWaitingOnYou)
            )
            .contentShape(Rectangle())
            .onTapGesture { selectSidebarChat(session) }
            // A temporary session (sidechat or sidequest): Archive and Delete on hover.
            .modifier(TemporaryRowActions(enabled: depth > 0 && session.record.sidechatOf != nil && session.record.workOf == nil
                                                   && session.record.automationID == nil && session.record.archivedAt == nil,
                                          id: session.id,
                                          archive: { withAnimation(.smooth(duration: 0.2)) { model.archive(session) } },
                                          delete: { pendingDelete = session }))
            // Drag onto a Studio to move the chat in. Project chats stay put.
            .modifier(ChatDrag(id: draggable && session.record.projectFolder == nil ? session.id : nil))
            .contextMenu { threadMenu(session) }
            #if DEBUG
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { SidebarDebug.rows[session.id] = $0 }
            #endif
    }

    /// Global pins ignore the selected page and its tag/activity filters.
    private func matchesPinnedSearch(_ session: ChatSession) -> Bool {
        matchesSearch(([session.title, session.projectName, model.studio(for: session)?.name ?? ""] + session.tags).joined(separator: " "))
    }

    private var visiblePinnedThreads: [ChatSession] {
        model.pinnedThreads.filter {
            !model.chatterboxFamilyIDs.contains($0.id) && threadFamily($0).contains(where: matchesPinnedSearch)
        }
    }

    private func pinnedSection(maxHeight: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            pinnedHeader.padding(.horizontal, 14).frame(height: Self.headerHeight)
            ScrollView {
                pinnedSessionList.environment(\.inPinnedSection, true)
            }
            .frame(height: min(pinnedContentHeight, max(44, maxHeight)))
            Divider().padding(.horizontal, 12).padding(.vertical, 6)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Pinned sessions")
        #if DEBUG
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { SidebarDebug.pinned = $0 }
        #endif
    }

    @ViewBuilder
    private var pinnedSessionList: some View {
        Group {
            if pinnedLayout == "list" {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(visiblePinnedThreads) { root in pinnedFamilyRows(root) }
                }
            } else {
                // Cards, as the projects show them (a thread's family inside its card).
                CardRows(items: visiblePinnedThreads, columns: pinnedLayout == "cards2" ? 2 : 1) { thread in
                    row(thread, number: nil, card: true).contextMenu { threadMenu(thread) }
                }
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 4)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { newHeight in
            let rounded = max(1, newHeight.rounded())
            if abs(pinnedContentHeight - rounded) >= 1 { pinnedContentHeight = rounded }
        }
    }

    private func pinnedFamilyRows(_ root: ChatSession) -> some View {
        let family = threadFamily(root).filter { $0.id == root.id || matchesPinnedSearch($0) }
        return ForEach(family) { session in
            pinnedRow(session).padding(.leading, session.id == root.id ? 0 : 18)
        }
    }

    private func pinnedRow(_ session: ChatSession) -> some View {
        // Compact, like Activity: status, then the title. Selected: the accent tint; waiting on
        // you: the leading bar (SessionMarks).
        return PinnedSidebarRow(session: session)
            .padding(.horizontal, 6)
            .background(RoundedRectangle(cornerRadius: 6).fill(model.selectedID == session.id ? SessionMarks.selectedFill : Color.clear))
            .needsYouBar(session.isWaitingOnYou)
            .contentShape(Rectangle())
            .onTapGesture { selectSidebarChat(session) }
            .modifier(ChatDrag(id: session.record.projectFolder == nil ? session.id : nil))
            .contextMenu { threadMenu(session) }
            #if DEBUG
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { SidebarDebug.pinnedRows[session.id] = $0 }
            .onDisappear { SidebarDebug.pinnedRows.removeValue(forKey: session.id) }
            #endif
    }

    /// A separate section above the selected page's threads.
    private var pinnedHeader: some View {
        HStack {
            Label("Pinned", systemImage: "pin.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .accessibilityAddTraits(.isHeader)
            Spacer()
            MonochromeIconToggle(
                selection: $pinnedLayout,
                options: [
                    .init(value: "list", icon: "list.bullet", label: "List"),
                    .init(value: "cards1", icon: "rectangle.grid.1x2", label: "Cards, one column"),
                    .init(value: "cards2", icon: "square.grid.2x2", label: "Cards, two columns"),
                ],
                compact: true
            )
            .accessibilityIdentifier("pinned-layout")
        }
    }

    // MARK: Dividers

    /// Dragging the line between two sections moves space from one to the other. Only open
    /// sections take part; Projects always stays open.
    private func divider(above: SidebarSection, below: SidebarSection, space: CGFloat, open: [SidebarSection]) -> some View {
        let upper = open.last { $0.rawValue <= above.rawValue }
        let lower = open.first { $0.rawValue >= below.rawValue }
        let active = upper != nil && lower != nil && upper != lower
        return ZStack {
            Rectangle().fill(Color.primary.opacity(0.08)).frame(height: 1)
            if active {
                Capsule().fill(Color.primary.opacity(0.18)).frame(width: 28, height: 3).opacity(0.0001)
            }
        }
        .frame(height: Self.dividerHeight)
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
        #if DEBUG
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { SidebarDebug.dividers[above.title] = $0 }
        #endif
        // AppKit owns the drag, so the lists around it can't take it, and the cursor is right.
        .overlay {
            if active, let upper, let lower {
                DividerHandle(
                    onDrag: { dy in
                        let start = dragStartWeights ?? weights
                        if dragStartWeights == nil { dragStartWeights = start }
                        let total = open.map { start[$0.rawValue] }.reduce(0, +)
                        guard total > 0, space > 0 else { return }
                        // Points to weight, keeping each side at least a few rows tall.
                        let perPoint = total / Double(space)
                        let pair = start[upper.rawValue] + start[lower.rawValue]
                        let minimum = Double(Self.minimumList) * perPoint
                        let top = min(max(start[upper.rawValue] + Double(dy) * perPoint, minimum), pair - minimum)
                        var next = start
                        next[upper.rawValue] = top
                        next[lower.rawValue] = pair - top
                        sectionWeights = next.map { String(format: "%.4f", $0) }.joined(separator: ",")
                    },
                    onEnd: { dragStartWeights = nil },
                    onDoubleClick: {
                        // Double-click a divider to even the sections out again.
                        withAnimation(.smooth(duration: 0.25)) { sectionWeights = "1,1,1" }
                    })
            }
        }
        .accessibilityElement()
        .accessibilityLabel("Resize \(above.title) and \(below.title)")
        .accessibilityHint("Drag up or down. Double-click to make the sections equal.")
        .accessibilityAdjustableAction { direction in
            guard let upper, let lower else { return }
            var next = weights
            let step = 0.1 * (next[upper.rawValue] + next[lower.rawValue])
            let delta = direction == .increment ? step : -step
            guard next[upper.rawValue] + delta > 0.05, next[lower.rawValue] - delta > 0.05 else { return }
            next[upper.rawValue] += delta
            next[lower.rawValue] -= delta
            sectionWeights = next.map { String(format: "%.4f", $0) }.joined(separator: ",")
        }
    }

    // MARK: The dock

    /// Archived, and any collapsed Studios or Chats, as buttons along the bottom. Full labels
    /// when they fit; icons and counts when the sidebar is narrow.
    private var sidebarDock: some View {
        let archived = model.archivedSessions
        let docked: [SidebarSection] = []
        return ViewThatFits(in: .horizontal) {
            dockRow(docked: docked, archived: archived, labels: true)
            dockRow(docked: docked, archived: archived, labels: false)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .overlay(alignment: .top) { Rectangle().fill(Color.primary.opacity(0.08)).frame(height: 1) }
    }

    private func dockChip(_ title: String, count: Int, icon: String, label: Bool, selected: Bool = false) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
            Text(label ? "\(title) \(count)" : "\(count)")
        }
        .font(.caption.weight(.medium))
        .lineLimit(1)
        .fixedSize()
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background(Capsule().fill(Color.primary.opacity(selected ? 0.14 : 0.08)))
        .contentShape(Capsule())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title), \(count)")
    }

    private func dockRow(docked: [SidebarSection], archived: [ChatSession], labels: Bool) -> some View {
        HStack(spacing: 6) {
            ForEach(docked, id: \.self) { section in
                Button { setCollapsed(section, false) } label: {
                    dockChip(section.title, count: count(of: section), icon: section.icon, label: labels)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Show \(section.title)")
                .accessibilityHint("Shows the section")
                .transition(.scale(scale: 0.6).combined(with: .opacity))
            }
            Spacer(minLength: 0)
            if !archived.isEmpty || model.showingArchive {
                Button { model.showingArchive = true } label: {
                    dockChip("Archived", count: archived.count, icon: "archivebox", label: labels, selected: model.showingArchive)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Archived sessions")
                .accessibilityIdentifier("open-archived-threads")
                #if DEBUG
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { SidebarDebug.archive = $0 }
                #endif
            }
        }
    }
}
