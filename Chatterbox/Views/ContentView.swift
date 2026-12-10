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

    @MainActor init(chatSwitch: ChatSwitchTransition? = nil, commandCenter: CommandCenterLayout? = nil) {
        _chatSwitch = State(initialValue: chatSwitch ?? ChatSwitchTransition())
        _commandCenter = State(initialValue: commandCenter ?? CommandCenterLayout())
    }

    var body: some View {
        Group {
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
        .alert("Background service",isPresented:Binding(get:{RuntimeClient.usesDaemon && RuntimeClient.shared.connected && RuntimeClient.shared.problem != nil},set:{if !$0{RuntimeClient.shared.clearProblem()}})){
            Button("OK"){RuntimeClient.shared.clearProblem()}
        } message:{Text(RuntimeClient.shared.problem ?? "")}
    }

    private var sidebarPane: AnyView {
        AnyView(VStack(spacing: 0) {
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
                if !model.showingAgentsSidebar {
                    DesktopOverviewControls().fixedSize()
                        #if DEBUG
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { SidebarDebug.viewToggle = $0 }
                        #endif
                }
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
            sidebarColumn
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
                            (model.sessions.first(where: { $0.id == id })
                                ?? model.archivedSessions.first(where: { $0.id == id }))?.title
                        },
                        defaultProjectFolder: model.selected?.record.projectFolder,
                        defaultStudioID: model.selected?.record.studioID,
                        availableProjects: model.sidebarProjects.compactMap { session in
                            session.record.projectFolder.map { (name: session.projectName, folder: $0) }
                        },
                        availableStudios: model.studios.map { (name: $0.name, id: $0.id) }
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
        if let id = displayedChatID, let session = model.sessions.first(where: { $0.id == id }) {
            ChatView(session: session, mainWindow: true).id(session.id)
        } else {
            alternateDetail
        }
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

    private var splitView: some View {
        @Bindable var model = model
        return AnyView(columnRoot)
        .modifier(ThemedWindow(scheme: themeScheme, background: themeBackground, highlight: themeHighlight))
        .frame(minWidth: 640, minHeight: 520)
        .background(ChatWindowReader { window in
            model.mainChatWindow = window
            if windowToolbarOwner == nil {
                windowToolbarOwner = WindowToolbar(model: model, bridge: chatToolbar)
            }
            windowToolbarOwner?.install(in: window)
        })
        .onChange(of: themeBackground) { windowToolbarOwner?.applyTheme() }
        .onAppear { model.revealMainChatWindow = { openWindow(id: "main") } }
        // What changed, once after an update brings new lines (Shared/Changelog.swift).
        .whatsNewNote(seeAll: {
            AppPreferences.defaults.set(SettingsView.Page.whatsNew.rawValue, forKey: "settingsPage")
            model.showingSettings = true
        })
        .sheet(isPresented: $model.showingCloneFromGitHub) { CloneFromGitHubView() }
        .sheet(isPresented: $model.showingNewProject) { NewProjectSheet().environment(model) }
        .sheet(item: $model.namingNewSession) { request in NewSessionSheet(request: request).environment(model) }
        .sheet(item: $model.pinSheet) { AddPinSheet(request: $0) }
        .sheet(item: $sidequestFrom) { parent in
            SidequestForm(agent: parent.record.backend.other.label, from: parent.record.backend.label, task: $sidequestTask) {
                model.newSidequest(of: parent, task: sidequestTask)
                sidequestFrom = nil
            }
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
        .onChange(of: model.selectedID) { _, id in
            Diagnostics.signposts.emitEvent("Chat picked")
            // Picking a chat leaves Settings.
            model.showingSettings = false
            if let session = model.selected, Attention.shared.isWatching(session) { Attention.shared.markSeen(id) }
            // A chat you open (like a new one) never hides behind the search or tag filter.
            if let session = model.sessions.first(where: { $0.id == id }), !isShown(session) {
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
        let text = ([session.title, session.projectName, model.studio(for: session)?.name ?? ""] + session.tags).joined(separator: " ")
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
            .compactMap { id in model.sessions.first { $0.id == id } }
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
            Picker("Sort By", selection: sort) {
                ForEach(ProjectSort.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .pickerStyle(.inline)
            Picker("Activity", selection: activity) {
                ForEach(ProjectActivity.allCases, id: \.self) { Text($0 == .all ? all : $0.label).tag($0) }
            }
            .pickerStyle(.inline)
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
            Image(systemName: (section == .studios || activeTag == nil) && activity.wrappedValue == .all
                  ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(section == .studios ? "Sort and filter sessions" : section == .chats ? "Sort and filter chats" : "Sort and filter projects")
        .accessibilityLabel(section == .studios ? "Sort and Filter Sessions" : "Sort and Filter")
    }

    private func row(_ session: ChatSession, number: Int?, card: Bool = false, expanded: Bool = false, iconOnly: Bool = false, forceList: Bool = false) -> some View {
        return Group {
            if !forceList && (card || sidebarCards) {
                ThreadCard(session: session, expanded: expanded, iconOnly: iconOnly, selected: model.selectedID == session.id, showsThumbnail: model.studioSidebarID != nil || model.showingHome) {
                    model.selectedID = session.id
                }
            } else {
                SidebarRow(session: session, shortcut: nil)
                    // Settings → Appearance → Sidebar: room between rows.
                    .padding(.vertical, sidebarRowSpacing / 2 + (model.showingChatsSidebar ? 6 : 0))
            }
        }
            .contentShape(Rectangle())
            .onTapGesture { model.selectedID = session.id }
            // Drag onto a Studio to move the chat in. Project chats stay put.
            .modifier(ChatDrag(id: session.record.projectFolder == nil ? session.id : nil))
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
        if model.canPinThread(session), session.record.archivedAt == nil {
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
        // A plain chat becomes a project: same conversation, now working in a folder you choose.
        if ChatPromotion.eligible(session) {
            Button("Make Project\u{2026}", systemImage: "folder.badge.plus") { makeProject(session) }
        }
        if session.record.projectFolder == nil, session.hasMessages {
            Button("Fork Session", systemImage: "arrow.triangle.branch") { model.fork(session) }
                .disabled(!model.canFork(session))
        }
        if let folder = session.record.projectFolder {
            ProjectStudioLinkMenu(folder: folder)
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
            if session.record.worktreeOf == nil, session.record.archivedAt == nil {
                Button("Convert to Studio\u{2026}", systemImage: "paintpalette") { beginNewStudio(from: session) }
                    .disabled(session.isRunning || session.isRestartingThread)
            }
            Divider()
            Button("Show in Finder", systemImage: "folder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: folder)]) }
            Button("Unbind from Folder", systemImage: "folder.badge.minus") { session.unbindProject() }
            Divider()
        }
        Menu("Tags", systemImage: "tag") {
            ForEach(model.allTags, id: \.self) { tag in
                Toggle(tag, isOn: Binding(get: { session.tags.contains { $0.caseInsensitiveCompare(tag) == .orderedSame } }, set: { _ in session.toggleTag(tag) }))
            }
            if !model.allTags.isEmpty { Divider() }
            Button("New Tag\u{2026}", systemImage: "plus") { newTag = ""; taggingSession = session }
        }
        if session.record.archivedAt == nil, session.record.projectFolder == nil, session.record.sidechatOf == nil {
            Menu("Move to Studio", systemImage: "paintpalette") {
                ForEach(model.activeStudios) { studio in
                    Button(studio.name) { beginNewStudio(from: session, destination: studio.id) }
                        .disabled(studio.id == session.record.studioID)
                }
                if !model.activeStudios.isEmpty { Divider() }
                Button("New Studio\u{2026}", systemImage: "plus") { beginNewStudio(from: session) }
                if model.studio(for: session) != nil {
                    Divider()
                    Button("Remove from Studio", systemImage: "minus.circle") { model.move(session, to: nil) }
                }
            }
            .disabled(session.isRunning)
        }
        if session.record.archivedAt == nil {
            NewSidechatControl(parent: session)
            if !session.isSidequest, !session.isWorkThread, session.record.automationID == nil {
                Button("Start a Work Thread\u{2026}", systemImage: "arrow.turn.down.right") { workFrom = session }
            }
            ThreadTaskMenu(session: session)
            if !session.isSidequest {
                Button("Sidequest to \(session.record.backend.other.label)\u{2026}", systemImage: "point.topleft.down.to.point.bottomright.curvepath") {
                    sidequestTask = ""; sidequestFrom = session
                }
            }
            Button(session.record.automationID != nil ? "End Automation Thread" : session.record.sidechatOf != nil ? "End Sidechat" : "Archive Session",
                   systemImage: "archivebox") {
                model.archive(session)
            }
        } else {
            Button("Unarchive Session", systemImage: "tray.and.arrow.up") { model.unarchive(session) }
        }
        Divider()
        Button(role: .destructive) { pendingDelete = session } label: {
            Label("Delete Session\u{2026}", systemImage: "trash")
        }
    }
}

private struct StudioCreationAlerts: ViewModifier {
    @Binding var naming: Bool
    @Binding var name: String
    @Binding var source: ChatSession?
    var destination: UUID?

    func body(content: Content) -> some View {
        content.sheet(isPresented: $naming, onDismiss: { source = nil }) {
            StudioDestinationSheet(source: source, initialName: name, destination: destination)
        }
    }
}

#if DEBUG
@MainActor enum StudioDestinationDebug {
    static var rootOrigin = CGPoint.zero
    static var folderFrame = CGRect.zero
    static var moveFrame = CGRect.zero
}
#endif

struct StudioDestinationSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let source: ChatSession?
    @State private var name: String
    @State private var destination: UUID?
    @State private var keepFolder = true
    @State private var error: String?

    init(source: ChatSession?, initialName: String, destination: UUID? = nil) {
        self.source = source
        _name = State(initialValue: initialName)
        _destination = State(initialValue: destination)
    }

    private var studio: Studio? { destination.flatMap { model.studio($0) } }
    private var isProject: Bool { source?.record.projectFolder != nil || source?.record.convertedProjectFolder != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(source == nil ? "New Studio" : "Move to Studio").font(.title2.bold())
            if source != nil {
                Picker("Destination", selection: $destination) {
                    Text("New Studio").tag(nil as UUID?)
                    ForEach(model.activeStudios) { studio in
                        Text(studio.name).tag(Optional(studio.id))
                    }
                }
                .accessibilityIdentifier("studioDestination")
            }
            if destination == nil {
                TextField("Studio name", text: $name).textFieldStyle(.roundedBorder)
            }
            if let source, let studio {
                Picker("Working folder", selection: $keepFolder) {
                    Text("Keep current folder").tag(true)
                    Text("Use Studio folder").tag(false)
                }.pickerStyle(.segmented)
                .accessibilityIdentifier("studioFolderChoice")
                #if DEBUG
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { StudioDestinationDebug.folderFrame = $0 }
                #endif
                Text(keepFolder ? source.workingFolder : studio.folder)
                    .font(.callout.monospaced()).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                Text(keepFolder ? "The thread joins this Studio and continues working in its current folder." : "The thread will work in the Studio’s shared folder. Changing folders resets Claude’s session; your visible history stays.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else if let source, isProject {
                let folder = source.workingFolder
                Text("The new Studio uses your existing folder: \(folder)")
                    .fixedSize(horizontal: false, vertical: true)
            }
            if source != nil {
                Text("History and drafts stay. No files move. Worktrees and Sidechats keep their own working folders.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if let error { Text(error).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(destination == nil ? (isProject ? "Convert" : "Create") : "Move") { submit() }
                    .keyboardShortcut(.defaultAction).accessibilityIdentifier("studioMove")
                    #if DEBUG
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { StudioDestinationDebug.moveFrame = $0 }
                    #endif
            }
        }
        .padding(24).frame(width: 480)
        .background(Color(nsColor: .windowBackgroundColor))
        #if DEBUG
        .onGeometryChange(for: CGPoint.self) { $0.frame(in: .global).origin } action: { StudioDestinationDebug.rootOrigin = $0 }
        #endif
    }

    private func submit() {
        guard destination == nil || studio != nil else { error = "This Studio is no longer available. Choose another destination."; return }
        let result: Studio?
        if let studio, let source {
            if isProject {
                result = model.convertProjectToStudio(source, into: studio, keepFolder: keepFolder)
            } else {
                result = model.joinStudio(source, studio: studio, keepFolder: keepFolder) ? studio : nil
            }
        } else if let source, isProject {
            result = model.convertProjectToStudio(source, named: name)
        } else {
            result = model.newStudio(named: name, moving: source)
        }
        if result != nil { dismiss() }
        else { error = "Couldn’t move this thread. Finish its reply or restart and check that both folders still exist." }
    }
}

struct NewSidechatControl: View {
    @Environment(AppModel.self) private var model
    let parent: ChatSession
    var iconOnly = false

    var body: some View {
        Group {
            if iconOnly {
                Button { model.askNewSidechat(of: parent) } label: {
                    Image(systemName: "bubble.left.and.bubble.right")
                }
                .buttonStyle(.plain).modifier(SideIcon.Tile())
            } else {
                Button("New Sidechat\u{2026}", systemImage: "bubble.left.and.bubble.right") { model.askNewSidechat(of: parent) }
            }
        }
        .accessibilityLabel("New Sidechat")
        .help("New Sidechat: a separate thread with a context handoff from this session, in the same folder")
    }
}

/// Lets a chat row be dragged onto a Studio; `nil` (a project chat) isn't draggable.
private struct ChatDrag: ViewModifier {
    let id: UUID?

    func body(content: Content) -> some View {
        if let id { content.draggable(id.uuidString) } else { content }
    }
}

/// A Studio's heading in the sidebar. While it's collapsed it shows whether a chat inside
/// is working or waiting on you.
private struct StudioRow: View {
    let studio: Studio
    let chats: [ChatSession]
    let collapsed: Bool
    var isDropTarget = false
    var pins: [Pin] = []
    var onOpenPin: () -> Void = {}
    var onNewChat: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            heading
            if !pins.isEmpty { PinPills(pins: pins, onOpen: onOpenPin).padding(.leading, 20) }
        }
        .padding(.vertical, 2)
        .background(RoundedRectangle(cornerRadius: 6)
            .fill(Color.highlight.opacity(isDropTarget ? 0.12 : 0))
            .padding(.horizontal, -6))
    }

    private var heading: some View {
        HStack(spacing: 6) {
            Image(systemName: "paintpalette")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(studio.name).lineLimit(1)
            Spacer(minLength: 0)
            if collapsed {
                if chats.contains(where: \.isWaitingOnYou) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color.attention)
                        .help("A session here is waiting on you")
                } else if chats.contains(where: { $0.isRunning || $0.hasBackgroundWork }) {
                    ActivitySpinner(color: .secondary).frame(width: 10, height: 10).help("A session here is working")
                } else if !chats.isEmpty {
                    Text("\(chats.count)").font(.caption.monospacedDigit()).foregroundStyle(.tertiary)
                }
            }
            Button(action: onNewChat) { Image(systemName: "square.and.pencil") }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help("New session in \(studio.name)")
                .accessibilityLabel("New Session in \(studio.name)")
        }
    }
}

/// Pinned threads can come from any sidebar page; identify their source quietly.
struct SessionOriginLabel: View {
    let session: ChatSession
    @Environment(AppModel.self) private var model

    static func text(for session: ChatSession, in model: AppModel) -> String {
        if session.record.projectFolder != nil { return "Project" }
        if let studio = model.studio(for: session) { return "Studio · \(studio.name)" }
        if session.record.studioID != nil { return "Studio" }
        return "Chat"
    }

    var body: some View {
        let text = Self.text(for: session, in: model)
        Text(text).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            .help(text)
    }
}

/// A change made here (tags, name, place, settings…) the background service hasn't confirmed
/// for a while: nothing shows for the first `RuntimeOutbox.slowAfter` seconds (RuntimeOutbox).
struct PendingSaveLabel: View {
    let session: ChatSession
    var compact = false
    var body: some View {
        if let status = RuntimeOutbox.shared.status(session.id) {
            switch status {
            case .saving:
                label("Saving\u{2026}", icon: "arrow.up.circle")
                    .help("A change to this session is on its way to Chatterbox's background service.")
            case .retrying(let problem):
                label("Not saved yet", icon: "arrow.clockwise.circle")
                    .help("A change to this session hasn't reached Chatterbox's background service yet; it keeps trying, and goes when it's back. (\(problem))")
            }
        }
    }
    private func label(_ text: String, icon: String) -> some View {
        Group {
            if compact { Image(systemName: icon).accessibilityLabel(text) } else { Label(text, systemImage: icon) }
        }
        .font(.caption2).foregroundStyle(.secondary)
    }
}

/// A pinned session in the sidebar, as compact as an Activity row: its status, then its title.
struct PinnedSidebarRow: View {
    @Environment(AppModel.self) private var model
    let session: ChatSession
    private let appearance = ReaderStyleSettings()

    var body: some View {
        HStack(spacing: 7) {
            // Always takes its slot, so titles line up with or without a status.
            ZStack {
                Color.clear
                if session.isWaitingOnYou {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color.attention)
                        .help("Needs your attention")
                } else if session.isRunning {
                    ActivitySpinner(color: appearance.style.color(for: session))
                        .help("\(session.record.provider.label) is working")
                } else if session.hasBackgroundWork {
                    ActivitySpinner(color: .secondary).help("Running in the background")
                } else if Attention.shared.unread.contains(session.id) {
                    Circle().fill(Color.highlight).frame(width: 6, height: 6).help("New reply")
                }
            }.frame(width: 11, height: 11)
            Text(session.record.projectFolder != nil ? session.projectName : session.title)
                .font(.caption.weight(session.isWaitingOnYou ? .semibold : .regular)).lineLimit(1)
            Spacer(minLength: 6)
            PendingSaveLabel(session: session, compact: true)
            // Where it's from, on the same line: "USA Archery", "Project", "Chat". A long
            // title gives way to it.
            Text(origin).font(.caption2).foregroundStyle(.secondary).lineLimit(1).fixedSize()
        }
        .padding(.vertical, 4).padding(.horizontal, 2)
        .help(pinnedHelp)
        .accessibilityElement(children: .combine)
    }

    /// A Studio session names its Studio; others say Project or Chat.
    private var origin: String {
        model.studio(for: session)?.name ?? SessionOriginLabel.text(for: session, in: model)
    }

    /// Where it lives ("Studio · USA Archery").
    private var pinnedHelp: String {
        let title = session.record.projectFolder != nil ? session.projectName : session.title
        return "\(title) · \(SessionOriginLabel.text(for: session, in: model))"
    }
}

/// Rows and cards in the sidebar's Pinned section (which names each one's place) rather than
/// in their own list (which marks them with a pin, first).
private struct InPinnedSectionKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    var inPinnedSection: Bool {
        get { self[InPinnedSectionKey.self] }
        set { self[InPinnedSectionKey.self] = newValue }
    }
}

/// The pin beside a pinned session's name in its own list.
struct PinnedMark: View {
    var body: some View {
        Image(systemName: "pin.fill").font(.system(size: 9, weight: .semibold)).foregroundStyle(.orange)
            .rotationEffect(.degrees(45)).accessibilityLabel("Pinned")
    }
}

struct SidebarRow: View {
    @Environment(\.inPinnedSection) private var inPinnedSection
    @Environment(\.inStudioList) private var inStudioList
    @Environment(AppModel.self) private var model
    /// Centers a shape (spinner, dot) on the first line of text, which it's baseline-aligned
    /// with; shapes have no baseline, so they'd otherwise sit on it and look low.
    static func centerOnTextLine(_ d: ViewDimensions) -> CGFloat { d.height / 2 + 4 }

    let session: ChatSession
    /// Shown while ⌘ is held.
    var shortcut: Int?
    /// A project's own pins, shown as pills under its name.
    var pins: [Pin] = []
    /// Called before a pill opens, so the page opens with this chat beside it.
    var onOpenPin: () -> Void = {}
    /// Inside a family card under its parent: a smaller name.
    var compact = false
    /// The parent's tags, not repeated on a child's row.
    var parentTags: [String] = []
    private var tags: [String] {
        session.tags.filter { tag in !parentTags.contains { $0.caseInsensitiveCompare(tag) == .orderedSame } }
    }
    private let appearance = ReaderStyleSettings()
    /// Settings → Appearance → Sidebar: room between a row's lines.
    @AppStorage("sidebarLineSpacing") private var lineSpacing = 2.0
    @AppStorage(ProjectSort.key) private var projectSort = ProjectSort.recent.rawValue

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            if let agent = DeskModel.shared.agents.first(where: { $0.id == session.record.agentID || $0.sessionID == session.id }) {
                DeskAgentAvatar(agent: agent, size: 17)
                    .alignmentGuide(.firstTextBaseline) { $0.height / 2 + 4 }
            } else if let folder = session.record.projectFolder, let icon = ProjectIcons.shared.icons[folder] {
                Image(nsImage: icon).resizable().scaledToFit().frame(width: 15, height: 15)
                    .clipShape(RoundedRectangle(cornerRadius: 3.5, style: .continuous))
                    .alignmentGuide(.firstTextBaseline) { $0.height / 2 + 4 }
                    .accessibilityLabel(session.projectName)
            }
            // A Studio chat shows its latest image, as its card on the Studios page does.
            if session.record.studioID != nil, let thumbnail = ThreadThumbnails.shared.images[session.id] {
                Image(nsImage: thumbnail).resizable().scaledToFill().frame(width: 30, height: 30)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Color.primary.opacity(0.12)))
                    .alignmentGuide(.firstTextBaseline) { $0.height / 2 + 4 }
                    .accessibilityHidden(true)
            }
            if session.record.bedrockModel != nil {
                Image(systemName: "cloud.fill")
                    .resizable().scaledToFit().frame(width: 11, height: 11)
                    .accessibilityLabel("Bedrock")
                    .foregroundStyle(.secondary)
                    .help("Amazon Bedrock")
            } else {
                Image(session.record.provider.iconName)
                    .resizable().scaledToFit().frame(width: 11, height: 11)
                    .accessibilityLabel(session.record.provider.label)
                    .foregroundStyle(.secondary)
                    .help(session.record.provider == session.record.backend ? session.record.provider.label : "Claude model via Codex")
            }
            if session.record.projectFolder != nil {
                VStack(alignment: .leading, spacing: lineSpacing) {
                    HStack(spacing: 4) {
                        if model.isPinnedThread(session), !inPinnedSection { PinnedMark() }
                        Text(session.projectName).font(compact ? .callout : nil).lineLimit(1)
                    }
                    if inStudioList { StudioProjectBadge() }
                    if model.isPinnedThread(session), inPinnedSection { SessionOriginLabel(session: session) }
                    if !tags.isEmpty {
                        TagPills(tags: tags)
                    }
                    if !pins.isEmpty {
                        PinPills(pins: pins, onOpen: onOpenPin)
                    }
                    // How far this checkout's branch has drifted from main (worktrees especially).
                    if let status = GitStatusStore.shared.status(for: session.record.projectFolder), let drift = status.mainDriftText {
                        Label(drift + (status.divergedAt.map { " \u{00B7} " + ShortAge.string(since: $0) } ?? ""), systemImage: "arrow.triangle.branch")
                            .font(.caption2)
                            .foregroundStyle((status.behindMain ?? 0) > 20 ? Color.orange : Color.secondary)
                            .help("\(status.branch ?? "This branch") against \(status.mainRef ?? "main"): \(status.aheadOfMain ?? 0) commits not on it, \(status.behindMain ?? 0) on it not here")
                    }
                    // Sorted by Most Active: today's turns, the number the order is based on.
                    if projectSort == ProjectSort.active.rawValue {
                        let today = session.activityRank.day
                        Label("\(today)", systemImage: "flame")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(today == 0 ? Color.secondary : Color.orange)
                            .help(today == 0 ? "No turns in the last 24 hours" : "\(today) turn\(today == 1 ? "" : "s") in the last 24 hours")
                    }
                    // What happened last, rather than the chat's title.
                    if let summary = session.lastActionSummary ?? (session.title != "New chat" ? session.title : nil) {
                        Text(summary).font(.caption.weight(session.isWaitingOnYou ? .semibold : .regular))
                            .foregroundStyle(session.isWaitingOnYou ? Color.attention : Color.metadata).lineLimit(1)
                            .help(session.title)
                    }
                }
                .help(session.record.projectFolder ?? "")
                .task(id: session.record.projectFolder) { ProjectIcons.shared.load(session.record.projectFolder) }
            } else {
                VStack(alignment: .leading, spacing: lineSpacing) {
                    HStack(spacing: 4) {
                        if model.isPinnedThread(session), !inPinnedSection { PinnedMark() }
                        Text(session.title).font(compact ? .callout : nil).lineLimit(1)
                    }
                    if model.isPinnedThread(session), inPinnedSection { SessionOriginLabel(session: session) }
                    if !tags.isEmpty { TagPills(tags: tags) }
                }
            }
            if session.record.automationID != nil {
                Label("Automation", systemImage: "clock.arrow.circlepath").font(.caption2).foregroundStyle(.secondary)
                    .help("This project's Automation thread: its scheduled runs report and ask here.")
            } else if session.record.workOf != nil {
                Text("Work").font(.caption2).foregroundStyle(.secondary)
                    .help("A work thread: it reports back to its front thread when it's done.")
            } else if session.record.sidechatOf != nil {
                Text("Temporary").font(.caption2).foregroundStyle(.secondary)
                    .help("A sidechat sharing its parent's folder. End Sidechat archives its history.")
            }
            Spacer(minLength: 0)
            if !session.queuedItems.isEmpty {
                QueuedCountBadge(count: session.queuedItems.count, isRunning: session.isRunning, accent: appearance.style.queuedColor)
            }
            PendingSaveLabel(session: session, compact: true)
            // A finished reply you haven't seen (waiting-on-you uses the yellow (!) badge instead).
            if Attention.shared.unread.contains(session.id) && !session.isWaitingOnYou {
                Circle().fill(Color.highlight).frame(width: 7, height: 7)
                    .alignmentGuide(.firstTextBaseline, computeValue: Self.centerOnTextLine)
                    .help("New reply")
            }
            if let shortcut {
                Text("\u{2318}\(shortcut)")
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(RoundedRectangle(cornerRadius: 4).fill(.quaternary))
                    .foregroundStyle(.secondary)
            } else if session.isWaitingOnYou {
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.attention)
                    .alignmentGuide(.firstTextBaseline, computeValue: Self.centerOnTextLine)
                    .help("Needs your attention")
            } else if session.isRunning {
                if let started = session.record.turnStartedAt {
                    TimelineView(.periodic(from: .now, by: 15)) { context in
                        let minutes = Int(context.date.timeIntervalSince(started)) / 60
                        if minutes >= 1 {
                            Text("\(minutes)m").font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                        }
                    }
                }
                ActivitySpinner(color: appearance.style.color(for: session))
                    .frame(width: 10, height: 10)
                    .alignmentGuide(.firstTextBaseline, computeValue: Self.centerOnTextLine)
                    .help("\(session.record.provider.label) is working")
            } else if session.hasBackgroundWork {
                // The reply is done, but a subagent or command is still going.
                ActivitySpinner(color: .secondary)
                    .frame(width: 10, height: 10)
                    .alignmentGuide(.firstTextBaseline, computeValue: Self.centerOnTextLine)
                    .help("Running in the background: \(session.backgroundTasks.map(\.title).joined(separator: ", "))")
            } else if session.record.projectFolder != nil {
                // How long the project has been quiet; faded once it's gone stale.
                let stale = session.isStale
                Text(ShortAge.string(since: session.lastActivity))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(stale ? .tertiary : .secondary)
                    .help("Last active \(session.lastActivity.formatted(.relative(presentation: .named)))" + (stale ? " (stale)" : ""))
            }
        }
        .padding(.trailing, {
            let hasStudio = !inStudioList && model.linkedStudio(for: session.record.projectFolder) != nil
            let hasBrowser = AgentBrowserClient.shared.tabCount(forSession: session.id) > 0
            return (hasStudio && hasBrowser) ? 52 : (hasStudio || hasBrowser) ? 28 : 0
        }())
        .overlay(alignment: .bottomTrailing) {
            HStack(spacing: 2) {
                SessionBrowserShortcut(session: session)
                if !inStudioList { LinkedStudioShortcut(folder: session.record.projectFolder) }
            }
        }
        .task(id: session.record.studioID == nil ? "" : ThreadThumbnails.key(session)) {
            if session.record.studioID != nil { ThreadThumbnails.shared.refresh(session) }
        }
    }
}

/// Compact queued prompt pill on Mac cards and sidebar rows, styled with the Queued Messages
/// color chosen in Appearance (stronger fill and outline once the turn finishes and prompts are ready).
struct QueuedCountBadge: View {
    let count: Int
    let isRunning: Bool
    let accent: Color
    var scale: CGFloat = 1
    var body: some View {
        HStack(spacing: 2.5 * scale) {
            Image(systemName: "clock")
                .font(.system(size: 8.5 * scale, weight: .bold))
            Text("\(count)")
                .font(.system(size: 10 * scale, weight: .bold).monospacedDigit())
        }
        .foregroundStyle(accent)
        .padding(.horizontal, 5.5 * scale)
        .padding(.vertical, 1.5 * scale)
        .background(accent.opacity(isRunning ? 0.16 : 0.26), in: Capsule())
        .overlay(Capsule().strokeBorder(accent.opacity(isRunning ? 0 : 0.55), lineWidth: 1))
        .fixedSize()
        .help(isRunning
              ? "\(count) queued prompt\(count == 1 ? "" : "s") waiting behind this turn"
              : "\(count) queued prompt\(count == 1 ? "" : "s") ready to send")
    }
}

/// A project's tags as small colored pills, wrapping onto more lines if needed. Hidden on cards
/// and rows when the sidebar's Show Tag Pills is off (`always`: shown anyway, as the quick switcher's).
struct TagPills: View {
    let tags: [String]
    var always = false
    @AppStorage("sidebarTagPills") private var shown = true

    var body: some View {
        if shown || always { pills }
    }

    private var pills: some View {
        FlowLayout(spacing: 4) {
            ForEach(tags, id: \.self) { tag in
                Text(tag)
                    .font(.system(size: 10, weight: .medium))
                    .lineLimit(1)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(Capsule().fill(Self.color(for: tag).opacity(0.22)))
                    .foregroundStyle(Self.color(for: tag))
            }
        }
    }

    /// The same tag always gets the same color.
    static func color(for tag: String) -> Color {
        let palette: [Color] = [.blue, .purple, .pink, .orange, .green, .teal, .indigo, .red, .mint, .brown]
        let hash = tag.lowercased().unicodeScalars.reduce(5381) { ($0 &* 33) &+ Int($1.value) }
        return palette[abs(hash) % palette.count]
    }
}

/// Lays children out left to right, wrapping to a new line when a row fills up.
struct FlowLayout: Layout {
    var spacing: CGFloat = 4

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, widest: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width { x = 0; y += rowHeight + spacing; rowHeight = 0 }
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
            widest = max(widest, x - spacing)
        }
        return CGSize(width: min(widest, width), height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, rowHeight: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > bounds.minX, x + size.width > bounds.maxX { x = bounds.minX; y += rowHeight + spacing; rowHeight = 0 }
            view.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

/// The sidebar on a chosen background.
private struct ThemedSidebar: ViewModifier {
    let background: String
    func body(content: Content) -> some View {
        let color = Theme.sidebar(background)
        content
            .scrollContentBackground(color == nil ? .automatic : .hidden)
            .background(color ?? .clear)
    }
}

/// The chat side, and the toolbar over it, on a chosen background.
private struct ThemedDetail: ViewModifier {
    let background: String
    func body(content: Content) -> some View {
        let color = Theme.background(background)
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(color ?? .clear)
            .toolbarBackground(color ?? .clear, for: .windowToolbar)
            .toolbarBackground(color == nil ? .automatic : .visible, for: .windowToolbar)
    }
}

/// Light or dark, and the highlight. Colors are read as views draw, so a change redraws all.
private struct ThemedWindow: ViewModifier {
    let scheme: String
    let background: String
    let highlight: String
    func body(content: Content) -> some View {
        content
            .id(background + "|" + highlight)
            .preferredColorScheme(Theme.colorScheme(background: background, scheme: scheme))
            .tint(highlight == "default" ? nil : Color.highlight)
    }
}


// MARK: - The sidebar's layout

/// The sidebar pages below Activity and the global pinned sessions.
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
        if model.showingStudiosSidebar {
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
                ActivitySidebar(search: searchText, cards: activityCards) { AnyView(threadMenu($0)) }
            } else if model.showingAgentsSidebar {
                AgentsSidebar(search: searchText) { AnyView(threadMenu($0)) }
            } else {
                // Activity first: what's working and what's new, above the sessions.
                SidebarActivityStrip(showsEmptyState: model.showingChatsSidebar).padding(.horizontal, 12).padding(.bottom, 6)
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
        case .chats: model.sidebarChats.count
        }
    }

    // MARK: Lists

    @ViewBuilder
    private func sectionList(_ section: SidebarSection) -> some View {
        if sidebarCards { cardSection(section) } else { listSection(section) }
    }

    /// A list's pinned sessions first (in their pinned order), then the rest as sorted.
    private func pinnedFirst(_ sessions: [ChatSession]) -> [ChatSession] {
        let order = model.pinnedThreadIDs
        let pinned = sessions.filter { order.contains($0.id) }.sorted { (order.firstIndex(of: $0.id) ?? 0) < (order.firstIndex(of: $1.id) ?? 0) }
        return pinned + sessions.filter { !order.contains($0.id) }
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

    private func cardSection(_ section: SidebarSection) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
                switch section {
                case .projects:
                    let threads = pinnedFirst(model.sidebarProjects.filter(projectActivity.includes)).flatMap(cardFamily)
                    if showsTagPills, !model.allTags.isEmpty { tagPills }
                    cardGrid(threads)
                    if threads.isEmpty { Text("No matching projects").font(.caption).foregroundStyle(.secondary) }
                case .chats:
                    let threads = pinnedFirst(model.sidebarChats.filter(chatActivity.includes)).flatMap(cardFamily)
                    if showsTagPills, !model.allTags.isEmpty { tagPills }
                    cardGrid(threads)
                    if threads.isEmpty { Text("No matching chats").font(.caption).foregroundStyle(.secondary) }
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
                if projects.isEmpty {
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
                let chats = pinnedFirst(model.sidebarChats.filter(isShown).filter(chatActivity.includes))
                if showsTagPills, !model.allTags.isEmpty { tagPills.listRowSeparator(.hidden) }
                ForEach(chats) { session in familyCard(session) }
                if chats.isEmpty {
                    Text(isFiltering || chatActivity != .all ? "No matching chats" : "Chats that aren't in a project or a Studio.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .scrollContentBackground(.hidden)
        .accessibilityLabel(section.title)
    }

    /// A thread family in list view, as one card: the thread on top, then its Sidechats and
    /// work threads (at most three until "Show N more"), then a project's worktrees with theirs.
    private func familyCard(_ root: ChatSession) -> some View {
        let children = model.sidechats(of: root).filter(isShown)
        let expansion = FamilyExpansion.shared
        let visible = expansion.visible(children, of: root.id)
        let branches = root.record.worktreeOf == nil && (root.record.projectFolder != nil || root.record.convertedProjectFolder != nil)
            ? model.worktrees(of: root) : []
        return VStack(alignment: .leading, spacing: 1) {
            familyRow(root, depth: 0)
            if !children.isEmpty, expansion.collapsed.contains(root.id) {
                FamilyCollapsedLine(parent: root.id, children: children)
            } else {
            ForEach(visible.shown) { familyRow($0, depth: 1, under: root) }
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

    /// One thread's row inside a family card; children indented, smaller, with their kind's mark.
    private func familyRow(_ session: ChatSession, depth: Int, under parent: ChatSession? = nil) -> some View {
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
            .onTapGesture { model.selectedID = session.id }
            // A temporary session (sidechat or sidequest): Archive and Delete on hover.
            .modifier(TemporaryRowActions(enabled: depth > 0 && session.record.sidechatOf != nil && session.record.workOf == nil
                                                   && session.record.automationID == nil && session.record.archivedAt == nil,
                                          id: session.id,
                                          archive: { withAnimation(.smooth(duration: 0.2)) { model.archive(session) } },
                                          delete: { pendingDelete = session }))
            // Drag onto a Studio to move the chat in. Project chats stay put.
            .modifier(ChatDrag(id: session.record.projectFolder == nil ? session.id : nil))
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
        model.pinnedThreads.filter { threadFamily($0).contains(where: matchesPinnedSearch) }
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
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { pinnedContentHeight = $0 }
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
            .onTapGesture { model.selectedID = session.id }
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
            Picker("Pinned layout", selection: $pinnedLayout) {
                Image(systemName: "list.bullet").help("List").tag("list")
                Image(systemName: "rectangle.grid.1x2").help("Cards, one column").tag("cards1")
                Image(systemName: "square.grid.2x2").help("Cards, two columns").tag("cards2")
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
            .controlSize(.small)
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

#if DEBUG
/// Where each divider is drawn, for interaction tests.
@MainActor enum SidebarDebug {
    static var dividers: [String: CGRect] = [:]
    static var archive: CGRect = .zero
    static var search: CGRect = .zero
    static var viewToggle: CGRect = .zero
    static var activity: CGRect = .zero
    static var pinned: CGRect = .zero
    static var headers: [String: CGRect] = [:]
    static var pinnedRows: [UUID: CGRect] = [:]
    /// List view's family cards, their rows, and their Show more / Show less buttons.
    static var families: [UUID: CGRect] = [:]
    static var rows: [UUID: CGRect] = [:]
    static var familyToggles: [UUID: CGRect] = [:]
    static var rowActions: [UUID: CGRect] = [:]
    static var familyHide: [UUID: CGRect] = [:]
    static var familyCollapsed: [UUID: CGRect] = [:]
}
#endif

/// Which thread families show all their children (ThreadFamilyLimit) in the sidebar's list and
/// cards, for as long as the app runs.
@MainActor @Observable final class FamilyExpansion {
    static let shared = FamilyExpansion()
    var ids: Set<UUID> = []
    func toggle(_ id: UUID) { if ids.contains(id) { ids.remove(id) } else { ids.insert(id) } }
    /// Families folded down to their parent and a one-line count (Hide), kept across launches.
    var collapsed: Set<UUID> = Set((AppPreferences.defaults.stringArray(forKey: "sidebarCollapsedFamilies") ?? []).compactMap(UUID.init)) {
        didSet { AppPreferences.defaults.set(collapsed.map(\.uuidString), forKey: "sidebarCollapsedFamilies") }
    }
    func toggleCollapsed(_ id: UUID) { if collapsed.contains(id) { collapsed.remove(id) } else { collapsed.insert(id) } }
    func visible(_ children: [ChatSession], of parent: UUID) -> (shown: [ChatSession], hidden: Int) {
        ThreadFamilyLimit.visible(children, expanded: ids.contains(parent), updatedAt: \.lastActivity) { $0.isWaitingOnYou || $0.isRunning }
    }
}

/// On hover over a temporary session's row: Archive and Delete at its right edge.
struct TemporaryRowActions: ViewModifier {
    let enabled: Bool
    let id: UUID
    let archive: () -> Void
    let delete: () -> Void
    @State private var hovered = false

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .trailing) {
                if enabled && hovered {
                    HStack(spacing: 2) {
                        Button(action: archive) { Image(systemName: "archivebox") }
                            .help("Archive")
                            .accessibilityLabel("Archive")
                        Button(action: delete) { Image(systemName: "trash") }
                            .help("Delete\u{2026}")
                            .accessibilityLabel("Delete")
                    }
                    .buttonStyle(.borderless)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6).padding(.vertical, 3)
                    // Solid, so the row's label underneath doesn't show through.
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .controlBackgroundColor)))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.primary.opacity(0.1)))
                    .padding(.trailing, 6)
                    .transition(.opacity)
                    #if DEBUG
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { SidebarDebug.rowActions[id] = $0 }
                    #endif
                }
            }
            // After the overlay, so the row and its buttons are one hover area: moving onto a
            // button no longer counts as leaving the row (which hid the buttons, then showed
            // them again, over and over).
            .contentShape(Rectangle())
            .onHover { hovered = enabled && $0 }
            #if DEBUG
            .onAppear { if TemporaryRowActions.forceHover, enabled { hovered = true } }
            #endif
    }

    #if DEBUG
    /// Tests: show the actions without a pointer.
    static var forceHover = false
    #endif
}

/// A collapsed family's one line: "▸ 4 threads · 1 working"; a click opens it again.
struct FamilyCollapsedLine: View {
    let parent: UUID
    let children: [ChatSession]
    var scale: CGFloat = 1
    var leading: CGFloat = 46

    var body: some View {
        let working = children.filter(\.isRunning).count, waiting = children.filter(\.isWaitingOnYou).count
        let parts = ["\(children.count) thread\(children.count == 1 ? "" : "s")",
                     working > 0 ? "\(working) working" : nil, waiting > 0 ? "\(waiting) need\(waiting == 1 ? "s" : "") you" : nil].compactMap { $0 }
        Button { withAnimation(.smooth(duration: 0.2)) { FamilyExpansion.shared.toggleCollapsed(parent) } } label: {
            HStack(spacing: 5) {
                Image(systemName: "chevron.right").font(.system(size: 8 * scale, weight: .bold))
                if waiting > 0 { Circle().fill(Color.attention).frame(width: 5 * scale, height: 5 * scale) }
                Text(parts.joined(separator: " \u{00B7} ")).font(.system(size: 10.5 * scale, weight: .medium))
            }
            .foregroundStyle(.secondary)
            .padding(.leading, leading).padding(.vertical, 3)
            .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Show this session's sidechats and sidequests")
        .accessibilityLabel("Show \(parts.joined(separator: ", "))")
        #if DEBUG
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { SidebarDebug.familyCollapsed[parent] = $0 }
        #endif
    }
}

/// The grab area of a divider between sidebar sections: drag to resize (reports how far the
/// pointer has moved down since the press), double-click to reset.
private struct DividerHandle: NSViewRepresentable {
    let onDrag: (CGFloat) -> Void
    let onEnd: () -> Void
    let onDoubleClick: () -> Void

    func makeNSView(context: Context) -> HandleView { HandleView() }
    func updateNSView(_ view: HandleView, context: Context) {
        view.onDrag = onDrag; view.onEnd = onEnd; view.onDoubleClick = onDoubleClick
    }

    final class HandleView: NSView {
        var onDrag: ((CGFloat) -> Void)?
        var onEnd: (() -> Void)?
        var onDoubleClick: (() -> Void)?
        private var startY: CGFloat?
        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func resetCursorRects() { addCursorRect(bounds, cursor: .resizeUpDown) }
        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2 { startY = nil; onDoubleClick?(); return }
            startY = screenY(event)
        }

        private func screenY(_ event: NSEvent) -> CGFloat {
            window.map { $0.convertPoint(toScreen: event.locationInWindow).y } ?? event.locationInWindow.y
        }
        override func mouseDragged(with event: NSEvent) {
            guard let startY else { return }
            // Screen coordinates rise upward; a drag down makes the upper section taller.
            onDrag?(startY - screenY(event))
        }
        override func mouseUp(with event: NSEvent) {
            guard startY != nil else { return }
            startY = nil
            onEnd?()
        }
    }
}

/// New Worktree (name it), Remove Worktree (confirm), and what git said if either failed.
private struct WorktreeAlerts: ViewModifier {
    @Environment(AppModel.self) private var model
    @Binding var parent: ChatSession?
    @Binding var name: String
    @Binding var removing: ChatSession?
    @Binding var error: String?

    func body(content: Content) -> some View {
        content
            .alert("New Worktree", isPresented: Binding(get: { parent != nil }, set: { if !$0 { parent = nil } })) {
                TextField("Branch name", text: $name)
                Button("Create") {
                    guard let project = parent else { return }
                    let branch = name
                    Task { do { try await model.newWorktree(of: project, name: branch) } catch { self.error = error.localizedDescription } }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("A separate copy of \(parent?.projectName ?? "the project") on its own branch, next to it, with its own chat. Work there won't touch main until you merge it.")
            }
            .alert("Remove Worktree?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } })) {
                Button("Remove", role: .destructive) {
                    guard let chat = removing else { return }
                    Task { do { try await model.removeWorktree(chat) } catch { self.error = error.localizedDescription } }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Deletes the worktree folder and archives its chat. The branch \u{201C}\(removing?.record.worktreeBranch ?? "")\u{201D} stays, so committed work isn't lost. Git won't remove it if it has uncommitted changes.")
            }
            .alert("Worktree", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(error ?? "")
            }
    }
}

/// Selecting here links navigation only; it never converts or moves a project.
struct ProjectStudioLinkMenu: View {
    @Environment(AppModel.self) private var model
    let folder: String
    var body: some View {
        Menu("Linked Studio", systemImage: "paintpalette") {
            Button {
                ProjectStudioLinks.shared.set(nil, for: folder)
            } label: {
                if ProjectStudioLinks.shared.studioID(for: folder) == nil { Label("None", systemImage: "checkmark") }
                else { Text("None") }
            }
            Divider()
            ForEach(model.activeStudios) { studio in
                Button { ProjectStudioLinks.shared.set(studio.id, for: folder) } label: {
                    if ProjectStudioLinks.shared.studioID(for: folder) == studio.id { Label(studio.name, systemImage: "checkmark") }
                    else { Text(studio.name) }
                }
            }
            if model.activeStudios.isEmpty { Text("Create a Studio first").foregroundStyle(.secondary) }
        }
    }
}

/// A project shortcut to chats in its one linked Studio.
struct LinkedStudioShortcut: View {
    @Environment(AppModel.self) private var model
    let folder: String?
    var compact = false
    var body: some View {
        if let folder, let studio = model.linkedStudio(for: folder) {
            Menu {
                Text(studio.name)
                Divider()
                let chats = model.chats(in: studio).sorted { $0.lastActivity > $1.lastActivity }
                ForEach(chats) { chat in
                    Button(chat.title) { model.openLinkedStudioChat(chat.id, for: folder) }
                }
                if chats.isEmpty { Text("No open sessions in this Studio") }
            } label: {
                Image(systemName: "paintpalette").font(.system(size: compact ? 12 : 14))
                    .frame(width: compact ? 18 : 24, height: compact ? 18 : 24).contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden)
            .foregroundStyle(.secondary)
            .help("Open a session in \(studio.name)")
            .accessibilityLabel("Open linked Studio: \(studio.name)")
        }
    }
}

/// A session shortcut to its Agent Browser tabs (mirrors `LinkedStudioShortcut`).
struct SessionBrowserShortcut: View {
    @Environment(AppModel.self) private var model
    let session: ChatSession
    var compact = false
    private var client: AgentBrowserClient { AgentBrowserClient.shared }
    var body: some View {
        let count = client.tabCount(forSession: session.id)
        if count > 0 {
            Button {
                model.selectedID = session.id
                client.selectSessionTab(session.id)
                model.showingAgentBrowser = true
            } label: {
                Image(systemName: "globe")
                    .font(.system(size: compact ? 12 : 14))
                    .frame(width: compact ? 18 : 24, height: compact ? 18 : 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("\(count) browser tab\(count == 1 ? "" : "s") — click to open")
            .accessibilityLabel("Open \(count) browser tab\(count == 1 ? "" : "s") for \(session.title)")
            .accessibilityIdentifier("session-browser-shortcut")
        }
    }
}

/// Live drag-and-drop reorder delegate for Studio rows in `StudioRail` and `StudioOverview`.
struct StudioReorderDropDelegate: DropDelegate {
    let targetID: UUID?
    let model: AppModel
    @Binding var draggingID: UUID?

    func validateDrop(info: DropInfo) -> Bool { draggingID != nil }

    func dropEntered(info: DropInfo) {
        guard let dragged = draggingID, let targetID, dragged != targetID else { return }
        withAnimation(.smooth(duration: 0.18)) {
            model.moveStudio(dragged, to: targetID)
        }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: draggingID != nil ? .move : .cancel)
    }

    func performDrop(info: DropInfo) -> Bool {
        let handled = draggingID != nil
        draggingID = nil
        return handled
    }
}

/// The first level of a Studio's sidebar: every Studio, with a badge for what needs you.
/// Picking one opens its newest session. Drag rows to reorder.
private struct StudioRail: View {
    @Environment(AppModel.self) private var model
    /// Opens ContentView's New Studio sheet.
    let newStudio: () -> Void
    /// Opens ContentView's rename prompt.
    let rename: (Studio) -> Void
    @State private var draggingID: UUID?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text("STUDIOS").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                    Spacer()
                    Button(action: newStudio) { Image(systemName: "plus") }
                        .buttonStyle(.borderless).help("New Studio").accessibilityLabel("New Studio")
                }
                .padding(.horizontal, 8).padding(.bottom, 4)
                ForEach(model.activeStudios) { studio in row(studio) }
            }
            .padding(.horizontal, 8).padding(.vertical, 12)
            .onHover { hovering in if hovering && draggingID != nil { draggingID = nil } }
        }
        .onDrop(of: [.plainText], delegate: StudioReorderDropDelegate(targetID: nil, model: model, draggingID: $draggingID))
        .background(Color.primary.opacity(0.03))
        .accessibilityLabel("Studios")
    }

    private func row(_ studio: Studio) -> some View {
        let selected = model.studioSidebarID == studio.id
        let attention = model.activeSessions.filter { $0.record.studioID == studio.id && Attention.shared.needsAttention($0) }.count
        return Button {
            draggingID = nil
            if let latest = model.chats(in: studio).first { model.selectedID = latest.id } else { model.studioSidebarID = studio.id }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "paintpalette").font(.caption).foregroundStyle(.secondary).frame(width: 14)
                Text(studio.name).font(.callout).lineLimit(1)
                Spacer(minLength: 2)
                if attention > 0 {
                    Text("\(attention)").font(.caption2.weight(.bold).monospacedDigit()).foregroundStyle(.white)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(Capsule().fill(Color.orange))
                }
            }
            .padding(.horizontal, 8).padding(.vertical, 6)
            .background(selected ? SessionMarks.selectedFill : .clear, in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(draggingID == studio.id ? 0.35 : 1.0)
        .onDrag {
            draggingID = studio.id
            return NSItemProvider(object: "studio-order:\(studio.id.uuidString)" as NSString)
        }
        .onDrop(of: [.plainText], delegate: StudioReorderDropDelegate(targetID: studio.id, model: model, draggingID: $draggingID))
        .help("\(studio.name) — drag to reorder")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .contextMenu {
            Button("New Claude Session") { model.askNewChat(in: studio, backend: .claude) }
            Button("New Codex Session") { model.askNewChat(in: studio, backend: .codex) }
            Divider()
            Button("Studio Instructions\u{2026}") { model.editingStudioInstructions = studio.id }
            Button("Tools\u{2026}") { model.editingStudioTools = studio.id }
            Button("Edit design.md") { studio.ensureDesignFile(); openForEditing(studio.designFile) }
            Button("Rename Studio\u{2026}") { rename(studio) }
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: studio.folder)]) }
            Button("Open Terminal Here") { model.openTerminal(at: studio.folder) }
            Divider()
            Button("Archive Studio") { model.archiveStudio(studio.id) }
        }
    }
}

/// A new session's name, asked first. Empty is fine: it's named from the first message.
private struct NewSessionSheet: View {
    let request: AppModel.NewSessionRequest
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    /// Put on the Desk: the new thread carries a task there, named from the first message.
    @State private var putOnDesk = false
    /// Combined goal for that Desk task (what done looks like together).
    @State private var deskGoal = ""
    @FocusState private var focused: Bool

    private var parent: ChatSession? { request.sidechatOf.flatMap { id in model.sessions.first { $0.id == id } } }

    private var place: String {
        let agent = request.backend.map { " with \($0.label)" } ?? ""
        if let parent {
            let name = parent.record.projectFolder != nil ? parent.projectName : parent.title
            return "A Sidechat in \(name), with a context handoff from this session"
        }
        if let studio = model.studio(request.studio) { return "In \(studio.name)" + agent }
        return "In Chats" + agent
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(parent == nil ? "New Session" : "New Sidechat").font(.headline)
            Text(place).font(.callout).foregroundStyle(.secondary)
            TextField("Name (optional)", text: $name)
                .textFieldStyle(.roundedBorder)
                .focused($focused)
                .onSubmit(start)
                .accessibilityLabel("Session name")
            Text(parent == nil ? "Leave it empty and it's named from your first message." : "Leave it empty and it's called Sidechat.")
                .font(.caption).foregroundStyle(.secondary)
            Toggle(isOn: $putOnDesk) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Put on the Desk")
                    Text("A task for it on the Desk, named from your first message.").font(.caption).foregroundStyle(.secondary)
                }
            }
            .toggleStyle(.checkbox)
            .accessibilityIdentifier("new-session-desk")
            if putOnDesk {
                VStack(alignment: .leading, spacing: 4) {
                    TextField("Our goal (optional — what does done look like together?)", text: $deskGoal)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(start)
                        .accessibilityLabel("Combined goal")
                        .accessibilityIdentifier("new-session-desk-goal")
                    Text("Your shared goal for this task, shown on its Desk card.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Start") { start() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 380)
        .onAppear { focused = true }
    }

    private func start() {
        model.startNewSession(request, name: name, putOnDesk: putOnDesk, deskGoal: putOnDesk ? deskGoal : nil)
        dismiss()
    }
}
