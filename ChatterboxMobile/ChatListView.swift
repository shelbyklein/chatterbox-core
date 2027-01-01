import SwiftUI

extension MobileStore {
    /// A Mac can offer a newer SF Symbol than this phone has.
    func viewIcon(_ view: MacToolbarView) -> String {
        if let name = chatList?.viewIcons?[view.id], UIImage(systemName: name) != nil { return name }
        return view.defaultIcon
    }
}

/// The Mac's chats on three pages, like the Mac's Home: Projects, Studios, and other Chats.
/// On iPad the open chat sits beside them; on iPhone it opens over them.
struct ChatListView: View {
    enum Page: String, CaseIterable, Identifiable {
        /// In this order in the tab bar. Activity: live sessions and unread replies. All:
        /// every non-Agent session at once, newest first.
        case activity, hubs, chats, projects, agents, all
        var id: String { rawValue }
        var title: String {
            switch self {
            case .projects: "Chatterbox"
            default: rawValue.capitalized
            }
        }
        @MainActor func icon(in store: MobileStore) -> String {
            switch self {
            case .all: "tray.full"
            case .projects: "apple.terminal"
            case .activity: store.viewIcon(.activity)
            case .hubs: store.viewIcon(.hubs)
            case .chats: store.viewIcon(.chats)
            case .agents: store.viewIcon(.agents)
            }
        }
        /// The one kind of group the page lists (All and Activity list every non-Agent / all kind).
        var kind: Companion.ChatGroup.Kind {
            switch self {
            case .projects: .projects
            case .hubs: .studio
            case .agents: .agents
            case .chats, .activity, .all: .chats
            }
        }
        func includes(_ kind: Companion.ChatGroup.Kind) -> Bool {
            if self == .activity { return true }
            if self == .all { return kind != .agents }
            return kind == self.kind
        }
        /// The tab a session of this kind lives on.
        static func home(for kind: Companion.ChatGroup.Kind?) -> Page {
            switch kind {
            case .projects: .projects
            case .studio: .hubs
            case .agents: .agents
            case .chats, nil: .chats
            }
        }
    }
    /// Set when the list is one of the home's bottom tabs: only that page, no page switcher.
    var fixedPage: Page? = nil
    /// Whether this tab is the one on screen: only that one opens a tapped notification's chat.
    var isSelected = true
    /// Pages this tab switches between (Chats and All), and the one shown.
    var scopes: [Page] = []
    var scope: Binding<String>? = nil
    @Environment(MobileStore.self) private var store
    /// List rows, or cards two to a row.
    @AppStorage("mobileChatListCards") private var showsCards = false
    @AppStorage("mobileStudioListMode") private var studioListMode = false
    @AppStorage(MobileMenuPreferences.itemsKey, store: AppPreferences.defaults) private var menuItemsRaw = MobileMenuPreferences.defaultRaw
    /// How each page orders its threads. Recent is the Mac's order (latest first).
    enum Sort: String, CaseIterable, Identifiable {
        case recent, name, active, tag
        var id: String { rawValue }
        var title: String { switch self { case .recent: "Recent"; case .name: "Name"; case .active: "Most Active"; case .tag: "By Tag" } }
        var icon: String { switch self { case .recent: "clock"; case .name: "textformat"; case .active: "flame"; case .tag: "tag" } }
    }
    @AppStorage("mobileChatListSort") private var sortName = Sort.recent.rawValue
    private var sort: Sort { Sort(rawValue: sortName) ?? .recent }
    @AppStorage("mobileChatListPage") private var pageName = Page.activity.rawValue
    private var page: Page { fixedPage ?? Page(rawValue: pageName) ?? .activity }
    @Environment(\.scenePhase) private var scenePhase
    /// Reliable foreground state from UIApplication (scenePhase can go stale on the Duo).
    private var isAppActive: Bool {
        MobileAppState.shared.isActive || (!MobileAppState.shared.isBackground && scenePhase == .active)
    }
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.railTab) private var railTab
    /// The list's own search field, at the top of what scrolls so it aligns cleanly with the cards.
    private var selectedComputerLabel: String? {
        guard showsComputerFilter, let hosts = store.hosts, !hosts.chatComputerFilter.isEmpty else { return nil }
        return hosts.paired.first { $0.computerKey == hosts.chatComputerFilter }?.computerLabel
    }

    private var listSearchField: AnyView? {
        let cards = page == .hubs ? Binding(get: { !studioListMode }, set: { studioListMode = !$0 }) : $showsCards
        let prompt = selectedComputerLabel.map { "Search \($0)" }
            ?? (page == .projects ? "Search projects"
                : allComputers ? "Search Chats"
                : fixedPage.map { "Search \($0.title)" } ?? "Search sessions")
        return AnyView(HStack(spacing: 8) {
            if browsingProjects {
                Button {
                    search = ""
                    browsingProjects = false
                } label: {
                    Image(systemName: "chevron.backward")
                        .frame(width: 32, height: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Return to Chatterbox")
                .accessibilityIdentifier("chatterbox-browse")
            }
            ListSearchField(text: $search, prompt: prompt)
            if showsComputerFilter, let hosts = store.hosts {
                ComputerFilterButton(hosts: hosts)
            }
            if (sizeClass == .regular || allComputers), page != .agents {
                // Keep layout next to search even on compact displays with two Macs.
                ListLayoutToggle(cards: cards)
            }
        })
    }
    /// Settings: Notifications, Appearance and Unpair, in one sheet.
    @State private var showingSettings = false
    @State private var menuSheet: MobileMenuOption?
    @State private var showingAutomations = false
    @State private var showingReports = false
    /// A report's session, opened once Reports has closed.
    @State private var reportPick: MobileReportPick?
    /// A run's session picked in Automations: opened once the sheet has closed.
    @State private var automationPick: UUID?
    @State private var newChatDestination: MobileChatDestination?
    @State private var chatOptionsDestination: MobileChatDestination?
    @State private var creatingChat = false
    @State private var addingAgent = false
    @State private var selectedHubID: UUID?
    @State private var selectedSpaceID: String?
    @State private var selection: UUID?
    @State private var selectedOwner: MobileStore?
    /// The chat that's open, kept if it drops out of the list (archived on the Mac).
    @State private var opened: Companion.ChatSummary?
    /// The chat brought back at launch (MobileOpenChat).
    @State private var reopened: UUID?
    /// Requests outlive transient detail views during split-view navigation.
    @State private var history: MobileChatHistory?
    @State private var historyOwnerKey: String?
    /// The active fold in window coordinates (provided once by the root observer); nil while flat.
    @Environment(\.foldDivision) private var division
    /// Native collapse/navigation state is used only by the closed-phone layout.
    @State private var columns = NavigationSplitViewVisibility.all
    @State private var compactColumn = NavigationSplitViewColumn.sidebar
    @State private var search = ""
    /// The Studio whose instructions are open.
    @State private var editingStudio: Companion.ChatGroup?
    @State private var selectedStudioID: String?
    private struct OwnedChat: Identifiable {
        let owner: MobileStore
        let chat: Companion.ChatSummary
        var id: String { "\(owner.computerKey)-\(chat.id.uuidString)" }
    }
    private struct OwnedPromotion: Identifiable {
        let owner: MobileStore
        let target: ChatPromotionTarget
        var id: String { "\(owner.computerKey)-\(target.id)" }
    }
    @State private var renaming: OwnedChat?
    @State private var promoting: OwnedPromotion?
    @State private var newTitle = ""
    @State private var managementError: String?
    @State private var mainRequest: MobileMainRequest?
    @State private var mainProblem: String?
    @State private var browsingProjects = false
    @State private var askingSidechat = false
    @State private var creatingSidechat = false
    @State private var showingArchive = false
    @State private var archivePick: Companion.ChatSummary?
    /// Wide (an iPad, an open iPhone Duo): About this thread is a column on the right, beside the
    /// conversation, opened from the About button on the session's bar (or its title).
    @State private var aboutColumn = MobileAboutColumn()
    /// The thread peeked at in that column, kept current like the open one.
    @State private var peekHistory: MobileChatHistory?
    @State private var peekOwnerKey: String?
    private var detailOwner: MobileStore { selectedOwner ?? store }
    private var multiHost: Bool { (store.hosts?.paired.count ?? 0) > 1 }
    private var railHostsSignature: String {
        store.hosts?.paired.map {
            "\($0.computerKey):\($0.computerLabel):\($0.problem == nil):\($0.hasRefreshedChats)"
        }.joined(separator: ",") ?? ""
    }

    var body: some View {
        GeometryReader { geometry in
            let split = verticalDivision(in: geometry.size)
            if sizeClass == .regular || split != nil {
              // Upright with no fold between two panes (an open Duo in portrait): the list is
              // a shelf over the conversation, which gets the whole width.
              // The whole screen's shape, keyboard included: measured by the safe area alone, the
              // keyboard coming up made an upright screen look wide, the layout switched under
              // the message box, and the keyboard went away again.
              let insets = geometry.safeAreaInsets
              let shelf = split == nil && geometry.size.height + insets.top + insets.bottom > geometry.size.width + insets.leading + insets.trailing
              Group {
               if shelf {
                listShelf(geometry.size)
               } else {
                let listWidth = split?.minX ?? min(380, max(300, geometry.size.width * 0.38))
                HStack(spacing: 0) {
                    NavigationStack { configuredSidebar().background(SafeAreaToOwnFrame().allowsHitTesting(false)) }
                        .accessibilityIdentifier("session-sidebar-pane")
                        .frame(width: listWidth)
                    if let split {
                        Color(uiColor: .systemBackground).frame(width: split.width)
                            .accessibilityHidden(true)
                    } else {
                        Divider()
                    }
                    conversationAndAbout(width: geometry.size.width - listWidth - (split?.width ?? 1))
                }
                // Unlike NavigationSplitView, these panes never offer a collapse button
                // or hide the sidebar when the user opens a conversation.
               }
              }
              .onChange(of: shelf, initial: true) {
                  aboutColumn.listShelf = shelf
                  // With no session open the list starts out, so the screen isn't empty.
                  if shelf, selectedChat == nil { aboutColumn.listShown = true }
              }
            } else {
                NavigationSplitView(columnVisibility: $columns, preferredCompactColumn: $compactColumn) {
                    configuredSidebar(railWidth: geometry.safeAreaInsets.trailing >= 40 ? geometry.size.width : nil)
                        .navigationSplitViewColumnWidth(min: 320, ideal: 380, max: 460)
                } detail: {
                    detail
                }
                .navigationSplitViewStyle(.balanced)
            }
        }
        .sheet(isPresented: $showingReports, onDismiss: {
            if let pick = reportPick { reportPick = nil; store.pendingChatOwnerKey = pick.ownerKey; store.pendingChat = pick.chat }
        }) { MobileReportsView { reportPick = $0 }.environment(store) }
        .sheet(isPresented: $showingAutomations, onDismiss: {
            if let id = automationPick { automationPick = nil; store.pendingChat = id }
        }) { MobileAutomationsView { automationPick = $0 }.environment(store) }
        .modifier(MobileNewChatPrompt(destination: $newChatDestination, creating: $creatingChat) { detail in
            showChat(detail.summary, initial: detail)
        })
        .modifier(mainDialogs)
        .sheet(item: $chatOptionsDestination) { destination in
            MobileNewChatSheet(start: { open($0.summary) },
                               studio: destination.studio, hub: destination.hub,
                               spaceFolder: destination.spaceFolder).environment(store)
        }
        .sheet(isPresented: $showingSettings) { MobileSettingsSheet().environment(store) }
        .sheet(item: $menuSheet) { option in
            switch option {
            case .secrets:
                NavigationStack {
                    MobileSecretsView().environment(store)
                        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { menuSheet = nil } } }
                }
            case .notifications:
                NavigationStack {
                    MobileNotificationSettings().environment(store)
                        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { menuSheet = nil } } }
                }
            case .appearance:
                MobileAppearanceSettings()
            case .whatsNew:
                NavigationStack {
                    MobileWhatsNew().environment(store)
                        .navigationTitle("What's New")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { menuSheet = nil } } }
                }
            default:
                EmptyView()
            }
        }
        .onChange(of: store.dismissSheetsToken) {
            showingSettings = false
            showingReports = false
            showingAutomations = false
            showingArchive = false
            newChatDestination = nil
            chatOptionsDestination = nil
            addingAgent = false
            editingStudio = nil
            promoting = nil
            menuSheet = nil
        }
        // This tab's ⋯ menu for the open Duo's rail (MobileRail.swift), kept current as the
        // page, its Studio, its layout, paired Macs or menu preferences change.
        .onAppear { registerRailMenu() }
        .onChange(of: "\(page)|\(isSelected)|\(showsCards)|\(studioListMode)|\(visibleStudios.first?.id ?? "")|\(menuItemsRaw)|\(showingChatterbox)|\(railHostsSignature)") { registerRailMenu() }
        .sheet(isPresented: $showingArchive, onDismiss: {
            if let chat = archivePick { archivePick = nil; open(chat) }
        }) { MobileArchivedSheet { archivePick = $0 }.environment(store) }
        .task(id: "\(store.pendingChat?.uuidString ?? "")|\(isAppActive)|\(fixedPage?.rawValue ?? "")|\(isSelected)") {
            guard let id = store.pendingChat, fixedPage == nil || isSelected else { return }
            let targetStore: MobileStore = {
                if let key = store.pendingChatOwnerKey,
                   let match = store.hosts?.paired.first(where: { $0.computerKey == key }) {
                    return match
                }
                if let match = store.hosts?.paired.first(where: { mac in
                    mac.chatList?.groups.contains(where: { $0.chats.contains { $0.id == id } }) == true
                }) {
                    return match
                }
                return store
            }()
            await targetStore.loadChats()
            guard !Task.isCancelled, store.pendingChat == id else { return }
            if let fixedPage {
                // The tab on screen opens it when it's the chat's own tab (ChatterboxTabs goes
                // there), or Activity/All.
                let group = targetStore.chatList?.groups.first { $0.chats.contains { $0.id == id } }
                let isAgent = group?.kind == .agents
                    || group?.chats.first(where: { $0.id == id })?.agentID != nil
                    || targetStore.latestAgents?.agents.contains(where: { $0.sessionID == id }) == true
                let home: Page = isAgent ? .agents : Page.home(for: group?.kind)
                guard fixedPage == .activity || (fixedPage == .all && (!isAgent || (store.hosts?.paired.count ?? 0) > 1)) || fixedPage == home else { return }
            }
            let targetChats = targetStore.chatList?.groups.flatMap(\.chats) ?? []
            if let chat = targetChats.first(where: { $0.id == id }) ?? targetStore.chatList?.directoryExtras?.first(where: { $0.id == id }) {
                open(chat, on: targetStore); store.pendingChat = nil; store.pendingChatOwnerKey = nil
            } else if let result = try? await targetStore.detail(id, since: nil), case .detail(let detail) = result {
                guard !Task.isCancelled, store.pendingChat == id else { return }
                open(detail.summary, on: targetStore); store.pendingChat = nil; store.pendingChatOwnerKey = nil
            }
        }
        .sheet(item: $promoting) { owned in
            ChatPromotionSheet(target: owned.target) { result in
                showChat(result.summary, initial: result, on: owned.owner)
            }
            .environment(owned.owner)
        }
        .alert("Rename Session", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } }), presenting: renaming) { owned in
            TextField("Name", text: $newTitle)
            Button("Rename") { rename(owned.chat, to: newTitle.trimmingCharacters(in: .whitespacesAndNewlines), on: owned.owner) }
                .disabled(newTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("Cancel", role: .cancel) { renaming = nil }
        }
        .alert("Couldn't rename session", isPresented: Binding(get: { managementError != nil }, set: { if !$0 { managementError = nil } })) {
            Button("OK", role: .cancel) { managementError = nil }
        } message: { Text(managementError ?? "") }
        .onChange(of: isAppActive) { _, active in
            if active {
                // App-level foreground refresh runs once in ChatterboxMobileApp; only fall back
                // when mounted standalone without MobileHosts (e.g. isolated tests).
                if store.hosts == nil, fixedPage == nil || isSelected {
                    Task { await store.loadChats(force: true) }
                }
                history?.refresh(in: detailOwner, force: true)
            } else if let selection, MobilePushNotifications.shared.readingChat == selection {
                MobilePushNotifications.shared.readingChat = nil
            }
        }
        // iOS may close the app while it's away: the next launch goes back to this chat.
        .onChange(of: openPlace) { _, place in
            MobileOpenChat.shared.note(place, in: railTab)
        }
        .task(id: "\(MobileAppState.shared.isBackground)|\(isSelected)") {
            guard !MobileAppState.shared.isBackground, fixedPage == nil || isSelected,
                  let place = MobileOpenChat.shared.take() else { return }
            await reopen(place)
        }
        // Deleted on the Mac meanwhile: the list, not an error.
        .onChange(of: history?.problem) { _, problem in
            if problem == "That session is gone.", let reopened, selection == reopened { closeChat() }
        }
        .onChange(of: isSelected) { _, selected in
            // Leave the thread on its way out. A notification or Desk link can then
            // open its own destination on arrival without racing a reset.
            if !selected { showThreadList() }
        }
        .onChange(of: page) { showThreadList() } // Chats ↔ All on the same tab.
        // Keep request ownership in the stable navigation parent. A detail view can
        // appear without its lifecycle tasks restarting after Back or a column change.
        .task(id: "\(isAppActive)|\(detailOwner.computerKey)") {
            guard isAppActive else { return }
            while !Task.isCancelled {
                if selection != nil { await history?.refresh(in: detailOwner).value }
                do { try await Task.sleep(for: .seconds(history?.detail?.summary.isRunning == true ? 1.2 : 4)) }
                catch { return }
            }
        }
        #if DEBUG
        // Simulator tests: open the first chat once the list arrives.
        .onChange(of: store.chatList?.revision, initial: true) { _, _ in
            if selection == nil, ProcessInfo.processInfo.environment["CHATTERBOX_TEST_OPEN"] != nil,
               let first = allChats.first { open(first) }
        }
        #endif
    }

    /// Upright and wide: the conversation across the whole width, and the session list as a
    /// shelf that slides in from the left over it (the button at the chat's top left, or a
    /// swipe in from the left edge). Picking a session, a tap outside it or a swipe left there
    /// puts it away, with or without a session open.
    private func listShelf(_ size: CGSize) -> some View {
        let listWidth = min(380, max(300, size.width * 0.6))
        let shown = aboutColumn.listShown
        func close() { withAnimation(.snappy(duration: 0.25)) { aboutColumn.listShown = false } }
        return ZStack(alignment: .leading) {
            conversationAndAbout(width: size.width)
            // A swipe in from the left edge brings the list out.
            Color.clear.frame(width: 18).frame(maxHeight: .infinity).contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 12).onEnded { drag in
                    if drag.translation.width > 30 { withAnimation(.snappy(duration: 0.25)) { aboutColumn.listShown = true } }
                })
                .accessibilityHidden(true)
            if shown {
                Color.black.opacity(0.35).ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture { close() }
                    .gesture(DragGesture(minimumDistance: 12).onEnded { if $0.translation.width < -30 { close() } })
                    .transition(.opacity)
                    .accessibilityIdentifier("list-shelf-dismiss")
            }
            // Made when it comes out, not slid in from off screen: a list laid out off screen
            // (Activity's) came in blank. Its search is kept; its scroll starts at the top.
            // No SafeAreaToOwnFrame here: measured while sliding in from off screen, it trimmed
            // the list's insets to that position and pushed its content out of sight. The
            // shelf is always at the screen's left edge, where the window's insets fit as is.
            if shown {
                NavigationStack { configuredSidebar() }
                    .accessibilityIdentifier("session-sidebar-pane")
                    .frame(width: listWidth)
                    .background(Color(uiColor: .systemBackground))
                    .shadow(color: .black.opacity(0.3), radius: 14)
                    .transition(.move(edge: .leading))
            }
        }
        .animation(.snappy(duration: 0.25), value: shown)
    }

    /// The open session, with About (or a peek) sliding in on its right: beside it when there's
    /// room for both, over its right side when not (one screen of an open Duo).
    private func conversationAndAbout(width: CGFloat) -> some View {
        let chat = aboutColumn.isOpen ? selectedChat : nil
        let columnWidth: CGFloat = aboutColumn.peek == nil ? 340 : 420
        let docked = width - columnWidth - 1 >= 360
        return HStack(spacing: 0) {
            NavigationStack { detail.environment(aboutColumn) }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityIdentifier("session-detail-pane")
                .modifier(BrowserBesidePane(hosts: store.hosts, isSelected: isSelected && !aboutColumn.listShelf))
            if let chat, docked {
                Divider()
                rightColumn(chat).frame(width: columnWidth)
                    .transition(.move(edge: .trailing))
            }
        }
        .overlay(alignment: .trailing) {
            if let chat, !docked {
                // Under the conversation's bar, so its buttons (About, Session Settings, •••)
                // stay in reach while About covers the rest.
                rightColumn(chat).frame(width: min(columnWidth, width - 24))
                    .clipShape(UnevenRoundedRectangle(topLeadingRadius: 14))
                    .shadow(color: .black.opacity(0.25), radius: 12)
                    .padding(.top, Self.conversationBarHeight)
                    .transition(.move(edge: .trailing))
            }
        }
        .clipShape(HorizontalClipShape())
        .animation(.snappy(duration: 0.25), value: aboutColumn.isOpen)
        .animation(.snappy(duration: 0.25), value: aboutColumn.peek?.id)
        .onChange(of: selection) { aboutColumn.peek = nil }
        .onChange(of: aboutColumn.peek?.id) { _, id in
            let owner = detailOwner
            if let id {
                if peekHistory?.id != id || peekOwnerKey != owner.computerKey {
                    peekHistory?.cancel()
                    peekHistory = MobileChatHistory(id: id, cache: owner.transcripts)
                    peekOwnerKey = owner.computerKey
                }
                peekHistory?.refresh(in: owner, force: true)
            } else {
                peekHistory?.cancel()
                peekHistory = nil
                peekOwnerKey = nil
            }
        }
        // A peek stays live while it's shown.
        .task(id: "\(aboutColumn.peek?.id.uuidString ?? "")|\(detailOwner.computerKey)|\(isAppActive)") {
            guard aboutColumn.peek != nil, isAppActive else { return }
            while !Task.isCancelled {
                await peekHistory?.refresh(in: detailOwner).value
                do { try await Task.sleep(for: .seconds(peekHistory?.detail?.summary.isRunning == true ? 1.2 : 4)) } catch { return }
            }
        }
    }

    /// The height of a session's navigation bar, which a slid-over column leaves uncovered.
    static let conversationBarHeight: CGFloat = 54

    /// The right-hand column: a peeked thread, or About.
    @ViewBuilder private func rightColumn(_ chat: Companion.ChatSummary) -> some View {
        let owner = detailOwner
        Group {
            if let peek = aboutColumn.peek, let peekHistory, peekHistory.id == peek.id {
                NavigationStack {
                    ChatDetailView(chat: peek, open: { open($0, on: owner) }, history: peekHistory, closeChat: { aboutColumn.peek = nil })
                        .id("\(owner.computerKey)-\(peek.id.uuidString)")
                        .environment(owner)
                        .toolbar {
                            ToolbarItem(placement: .topBarLeading) {
                                Button { aboutColumn.peek = nil } label: { Label("About", systemImage: "chevron.backward") }
                                    .accessibilityIdentifier("peek-back")
                            }
                            ToolbarItem(placement: .topBarTrailing) {
                                Button { let full = peek; aboutColumn.peek = nil; open(full, on: owner) } label: {
                                    Label("Open in Full", systemImage: "arrow.up.left.and.arrow.down.right")
                                }
                                .accessibilityIdentifier("peek-open-full")
                            }
                        }
                }
                .accessibilityIdentifier("peekColumn")
            } else {
                NavigationStack { aboutColumnContent(chat, owner: owner) }
                    // Swipe right from its left edge to put it away (Shelby, 2026-11-20): a thin
                    // strip, so a swipe never lands on one of its buttons.
                    .overlay(alignment: .leading) {
                        Color.clear
                            .frame(width: 22)
                            .contentShape(Rectangle())
                            .gesture(DragGesture(minimumDistance: 12).onEnded { drag in
                                if drag.translation.width > 50, abs(drag.translation.height) < 80 {
                                    withAnimation(.snappy(duration: 0.25)) { aboutColumn.isOpen = false }
                                }
                            })
                            .accessibilityHidden(true)
                    }
                    .accessibilityIdentifier("aboutColumn")
            }
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .background(SafeAreaToOwnFrame().allowsHitTesting(false))
    }

    /// On a closed Duo the system moves bar items into its side rail. Keep the menu
    /// there and give the title and actions the full width above the list.
    private var allComputers: Bool { (page == .all || page == .chats || page == .projects) && multiHost }
    private var showsComputerFilter: Bool { (page == .all || page == .chats || page == .activity) && multiHost }

    private func configuredSidebar(railWidth: CGFloat? = nil) -> some View {
        let searchPrompt = selectedComputerLabel.map { "Search \($0)" }
            ?? (showsComputerFilter ? "Search all Macs" : fixedPage.map { "Search \($0.title)" } ?? "Search sessions")
        return sidebar
            .safeAreaInset(edge: .top, spacing: 0) {
                if !showsComputerFilter {
                    if fixedPage == nil { pagePicker } else if scopes.count > 1, scope != nil { scopePicker }
                }
            }
            .navigationTitle(page == .all && multiHost ? "Chats" : fixedPage?.title ?? store.connection?.macName ?? "Chatterbox")
            .navigationBarTitleDisplayMode(.inline)
            .refreshable {
                if let hosts = store.hosts, hosts.paired.count > 1 { await hosts.refreshAll(force: true) }
                else { await store.loadChats(force: true) }
            }
            .modifier(ListSearch(
                wide: sizeClass == .regular,
                text: $search,
                prompt: searchPrompt,
                trailing: showsComputerFilter ? store.hosts.map { AnyView(ComputerFilterButton(hosts: $0)) } : nil
            ))
            .modifier(WideListHeader(on: railWidth == nil) {
                pageHeader(showMenu: !MobileRail.shared.isDrawn)
            })
            .sheet(item: $editingStudio) { group in
                if let id = group.studioID {
                    StudioInstructionsEditor(title: group.title, studio: id, initial: group.instructions ?? "")
                }
            }
            .toolbar {
                if let railWidth {
                    ToolbarItem(placement: .topBarTrailing) { pageMenu }
                    ToolbarItem(placement: .principal) {
                        pageHeader(showMenu: false).closedDuoHeader(width: railWidth)
                    }
                }
            }
    }

    private func pageHeader(showMenu: Bool) -> some View {
        HStack(spacing: 0) {
            Text(page == .all && multiHost ? "Chats" : browsingProjects ? "Projects" : fixedPage?.title ?? store.connection?.macName ?? "Chatterbox")
                .font(.headline).lineLimit(1)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("thread-list-title")
            Spacer(minLength: 4)
            MobileThreadSearchButton(open: open, openOnHost: { open($0, on: $1) })
            newChatMenu
            if showMenu { pageMenu }
        }
        .buttonStyle(.plain)
        .foregroundStyle(.primary)
        .font(.system(size: 18, weight: .medium))
    }

    /// The reserved division is expressed in the probe's coordinates, matching this view.
    /// Horizontal laptop folds keep the ordinary side-by-side session layout.
    private func verticalDivision(in size: CGSize) -> CGRect? {
        guard let division, division.height > division.width,
              division.minX > 0, division.maxX < size.width else { return nil }
        return division
    }

    /// iPad's sidebar style beside the chat; the iPhone's grouped list on its own.
    @ViewBuilder
    private var sidebar: some View {
        if page == .activity {
            activityPage
        } else if page == .agents {
            agentsPage
        } else if page == .hubs {
            MobileHubsView(
                selectedHubID: $selectedHubID,
                selectedSpaceID: $selectedSpaceID,
                search: search,
                listSearchField: listSearchField,
                listMode: studioListMode,
                selectedChat: selection.map { .init(computer: detailOwner.computerKey, chat: $0) },
                isNewReply: { isNewReply($0, on: $1) },
                open: { open($0, on: $1) },
                openAgentChat: { sessionID in
                    if let chat = allChats.first(where: { $0.id == sessionID }) {
                        open(chat)
                    } else {
                        Task {
                            if let result = try? await store.detail(sessionID, since: nil), case .detail(let detail) = result {
                                open(detail.summary)
                            }
                        }
                    }
                },
                startNewThread: { hubID, spaceFolder in
                    if !creatingChat { newChatDestination = MobileChatDestination(hub: hubID, spaceFolder: spaceFolder) }
                },
                openByID: { openChatByID($0, on: $1) },
                startMain: startMain,
                setMain: setMain,
                askMain: { mainRequest = $0 },
                chatActions: { chat, owner in AnyView(chatActions(chat, on: owner)) }
            )
            .environment(store)
        } else if showingChatterbox, let target = chatterboxTarget {
            chatterboxHome(target.chat, on: target.owner)
        } else if showsCards {
            chatCards
        } else if sizeClass == .regular {
            // Each family is a section of its own: compact spacing keeps them close.
            chatList.listStyle(.sidebar).listSectionSpacing(.compact)
        } else {
            // As the card view: each family a 14 pt rounded block, 16 pt from the edges and 10 pt
            // apart. A plain list with the blocks drawn per row (rowShape), since a grouped
            // list clips them to iOS's own, larger rounding.
            chatList.listStyle(.plain).scrollContentBackground(.hidden).background(Color(uiColor: .systemGroupedBackground))
        }
    }

    /// Activity is a destination of its own; opening a row uses this page's same detail pane.
    private var activityPage: some View {
        let visibleStores = multiHost ? (store.hosts?.visiblePaired ?? [store]) : [store]
        let hasAnyList = visibleStores.contains { $0.chatList != nil }
        return VStack(alignment: .leading, spacing: 0) {
            if !multiHost {
                loadingStatus.padding(.horizontal, 16)
                if let problem = store.problem {
                    MobileProblemCard(problem, updated: store.chatsUpdatedAt) { await store.loadChats() }
                        .padding(.horizontal, 16).padding(.vertical, 8)
                }
            } else {
                ForEach(visibleStores, id: \.computerKey) { mac in
                    if mac.problem != nil {
                        Label(mac.computerLabel + " offline · Last known threads", systemImage: "wifi.slash")
                            .font(.caption).foregroundStyle(.secondary)
                            .padding(.horizontal, 16).padding(.top, 6)
                    } else if !mac.hasRefreshedChats {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("Connecting to " + mac.computerLabel + "…")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 16).padding(.top, 6)
                    }
                }
            }
            if hasAnyList {
                MobileNewReplies(
                    activity: store.chatList?.activity ?? [],
                    chats: allChats,
                    stores: visibleStores,
                    summary: summary(for:),
                    open: open,
                    openOnHost: { open($0, on: $1) },
                    rename: { beginRename($0) },
                    renameOnHost: { beginRename($0, on: $1) },
                    dedicated: true,
                    query: search,
                    cards: showsCards
                )
            } else { Spacer() }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(uiColor: .systemGroupedBackground))
        .accessibilityIdentifier("activity-page")
    }

    /// Top-level Agents list: dedicated category separate from Projects, Hubs, and Chats.
    private var agentsPage: some View {
        let chats = (store.chatList?.groups ?? [])
            .filter { $0.kind == .agents }
            .flatMap(\.chats)
        return MobileAgentsList(
            query: search,
            selectedID: sizeClass == .regular ? selection : nil,
            listSearchField: listSearchField,
            agentChats: chats,
            adding: $addingAgent,
            open: open,
            openByID: { sessionID in
                openChatByID(sessionID, on: store)
            },
            openOnHost: { chat, owner in
                open(chat, on: owner)
            },
            openByIDOnHost: { sessionID, owner in
                openChatByID(sessionID, on: owner)
            }
        )
        .environment(store)
    }

    private func openChatByID(_ sessionID: UUID, on owner: MobileStore) {
        if let chat = owner.directoryChats.first(where: { $0.id == sessionID }) {
            open(chat, on: owner)
        } else {
            Task {
                if let result = try? await owner.detail(sessionID, since: nil), case .detail(let detail) = result {
                    open(detail.summary, on: owner)
                }
            }
        }
    }

    /// The page's groups; a search looks through every page.
    /// Agent sessions live in their own top-level Agents category, never Projects, Studios, or Chats.
    private var groups: [Companion.ChatGroup] {
        let all = (store.chatList?.groups ?? []).filter { $0.kind != .agents }.map { group -> Companion.ChatGroup in
            var copy = group
            copy.chats = group.chats.filter { $0.agentID == nil }
            return copy
        }
        // A tab searches its own page; the switcher's search looks through every page.
        let everyChat = all.flatMap(\.chats)
        // Sidequests sit inside the card of the chat that started them, as rows like its
        // Sidechats: each moves to its parent's list, right after the parent.
        let lists = Self.nestingSidequests(all, everyChat: everyChat)
        let shown = filtered(search.isEmpty || fixedPage != nil ? lists.filter { page.includes($0.kind) } : lists)
                return sorted(page == .all ? Self.mixed(shown) : shown)
    }

    /// Each sidequest whose parent is listed moves into the parent's group, just after it and
    /// its other sidequests (a sidequest of a project can be filed under Chats), so it nests in
    /// the parent's card instead of standing alone or being left out.
    static func nestingSidequests(_ groups: [Companion.ChatGroup], everyChat: [Companion.ChatSummary]) -> [Companion.ChatGroup] {
        let allIDs = Set(everyChat.map(\.id))
        var movingByParent: [UUID: [Companion.ChatSummary]] = [:]
        var movingIDs: Set<UUID> = []
        for chat in everyChat {
            guard chat.worktreeBranch == nil, let parent = chat.sidequestOf, allIDs.contains(parent) else { continue }
            movingByParent[parent, default: []].append(chat)
            movingIDs.insert(chat.id)
        }
        guard !movingIDs.isEmpty else { return groups }
        for (parent, list) in movingByParent where list.count > 1 {
            movingByParent[parent] = list.sorted { $0.updatedAt > $1.updatedAt }
        }
        return groups.map { group in
            var group = group
            var chats: [Companion.ChatSummary] = []
            chats.reserveCapacity(group.chats.count)
            for chat in group.chats where !movingIDs.contains(chat.id) {
                chats.append(chat)
                if let quests = movingByParent[chat.id] {
                    chats.append(contentsOf: quests)
                }
            }
            group.chats = chats
            return group
        }
    }

    /// Pinned's one list: the Mac's pinned sessions, in the Mac's order.
    static func pinned(_ groups: [Companion.ChatGroup]) -> [Companion.ChatGroup] {
        let chats = groups.flatMap(\.chats).filter { $0.pinnedRank != nil }.sorted { ($0.pinnedRank ?? 0) < ($1.pinnedRank ?? 0) }
        return chats.isEmpty ? [] : [Companion.ChatGroup(id: "pinned", kind: .chats, title: "Pinned", chats: chats)]
    }

    /// All's one list: every page's sessions together, newest first, each project's or chat's
    /// worktrees, work threads, sidequests, and sidechats still right after it.
    static func mixed(_ groups: [Companion.ChatGroup]) -> [Companion.ChatGroup] {
        var families: [[Companion.ChatSummary]] = []
        for group in groups {
            for chat in group.chats {
                if (chat.worktreeBranch != nil || chat.nestedParentID != nil), group.chats.first?.id != chat.id, !families.isEmpty { families[families.count - 1].append(chat) }
                else { families.append([chat]) }
            }
        }
        let chats = families.sorted { a, b in a.map(\.updatedAt).max()! > b.map(\.updatedAt).max()! }.flatMap { $0 }
        return chats.isEmpty ? [] : [Companion.ChatGroup(id: "all", kind: .chats, title: "All Sessions", chats: chats)]
    }

    /// Studio sessions keep their picture on the All page's cards.
    private var studioChatIDs: Set<UUID> {
        Set((store.chatList?.groups ?? []).filter { $0.kind == .studio }.flatMap(\.chats).map(\.id))
    }

    /// The groups in the chosen order. A project's worktrees and sidechats, listed right after
    /// it, move with it. By Tag regroups projects under each of their tags, untagged last.
    private func sorted(_ groups: [Companion.ChatGroup]) -> [Companion.ChatGroup] {
        guard sort != .recent else { return groups }
        func families(_ chats: [Companion.ChatSummary]) -> [[Companion.ChatSummary]] {
            var result: [[Companion.ChatSummary]] = []
            for chat in chats {
                if (chat.worktreeBranch != nil || chat.nestedParentID != nil), !result.isEmpty { result[result.count - 1].append(chat) }
                else { result.append([chat]) }
            }
            return result
        }
        func ordered(_ chats: [Companion.ChatSummary]) -> [Companion.ChatSummary] {
            families(chats).sorted { a, b in
                let x = a[0], y = b[0]
                switch sort {
                case .active:
                    let ka = (x.turnsToday ?? 0, x.turnsThisWeek ?? 0, x.turnsPerDay ?? 0)
                    let kb = (y.turnsToday ?? 0, y.turnsThisWeek ?? 0, y.turnsPerDay ?? 0)
                    if ka != kb { return ka > kb }
                    return x.updatedAt > y.updatedAt
                default:
                    return (x.project ?? x.title).localizedStandardCompare(y.project ?? y.title) == .orderedAscending
                }
            }.flatMap { $0 }
        }
        guard sort == .tag else {
            return groups.map { var group = $0; group.chats = ordered(group.chats); return group }
        }
        return groups.flatMap { group -> [Companion.ChatGroup] in
            let all = families(group.chats)
            let tags = Set(all.flatMap { $0[0].tags ?? [] }).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            guard !tags.isEmpty else { var plain = group; plain.chats = ordered(group.chats); return [plain] }
            var result = tags.map { tag in
                Companion.ChatGroup(id: "\(group.id)-tag-\(tag)", kind: group.kind, title: tag,
                                    chats: ordered(all.filter { $0[0].tags?.contains(tag) == true }.flatMap { $0 }))
            }
            let untagged = all.filter { ($0[0].tags ?? []).isEmpty }.flatMap { $0 }
            if !untagged.isEmpty { result.append(Companion.ChatGroup(id: "\(group.id)-untagged", kind: group.kind, title: "No Tag", chats: ordered(untagged))) }
            return result
        }
    }

    /// Turn count shown beside the flame while sorting by activity.
    static func activityLine(_ chat: Companion.ChatSummary) -> String? {
        if let day = chat.turnsToday, day > 0 { return "\(day)" }
        if let week = chat.turnsThisWeek, week > 0 { return "\(week)" }
        if let rate = chat.turnsPerDay, rate > 0 { return rate >= 1 ? "\(Int(rate.rounded()))" : "<1" }
        return nil
    }

    /// Each Studio is named; the Projects and Chats pages are their own heading, except in a search.
    private func showsHeader(_ group: Companion.ChatGroup) -> Bool {
        group.id != "all" && (group.kind == .studio || page == .all || sort == .tag || (!search.isEmpty && fixedPage == nil))
    }

    private func waiting(on page: Page) -> Int {
        (store.chatList?.groups ?? []).filter { page.includes($0.kind) }.flatMap(\.chats).filter(\.isWaitingOnYou).count
    }

    /// Projects · Studios · Chats, with a count of chats waiting on you on each.
    private var pagePicker: some View {
        Picker("Page", selection: Binding(get: { page }, set: { new in withAnimation(.easeOut(duration: 0.2)) { pageName = new.rawValue } })) {
            ForEach(Page.allCases) { page in
                let count = waiting(on: page)
                Text(count > 0 ? "\(page.title) \(count)" : page.title).tag(page)
            }
        }
        .pickerStyle(.segmented)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(.bar)
        .accessibilityIdentifier("home-pages")
    }

    private func open(_ chat: Companion.ChatSummary, on owner: MobileStore) {
        showChat(chat, initial: nil, on: owner)
    }

    @ViewBuilder private func hostedChats(_ hosts: MobileHosts, cards: Bool) -> some View {
        let projectsOnly = page == .projects
        let computers = projectsOnly
            ? hosts.paired
            : hosts.paired.filter { hosts.chatComputerFilter.isEmpty || $0.computerKey == hosts.chatComputerFilter }
        let sections = HostedChatFamily.groups(computers, search: search, sort: sort, kind: page == .all ? nil : page.kind)
        ForEach(computers, id: \.computerKey) { mac in
            if mac.problem != nil {
                Label(mac.computerLabel + " offline · Last known threads", systemImage: "wifi.slash")
                    .font(.caption).foregroundStyle(.secondary)
            } else if !mac.hasRefreshedChats {
                Text("Connecting to " + mac.computerLabel + "…").font(.caption).foregroundStyle(.secondary)
            }
        }
        if sections.isEmpty && computers.allSatisfy(\.hasRefreshedChats) {
            if search.isEmpty {
                ContentUnavailableView(
                    projectsOnly ? "No Projects" : "No Chats",
                    systemImage: projectsOnly ? page.icon(in: store) : "bubble.left.and.bubble.right",
                    description: Text(projectsOnly ? "Projects you open on your Macs show up here."
                                      : "Chats outside a Hub or project show up here.")
                )
            } else {
                ContentUnavailableView.search(text: search)
            }
        }
        ForEach(sections) { section in
            if !section.id.isEmpty { Text(section.id).font(.footnote.weight(.semibold)).foregroundStyle(.secondary) }
            if cards {
                MobileAdaptiveCardGrid(
                    items: section.families,
                    columns: cardColumns,
                    spacing: 10,
                    isFullWidth: { item in
                        !item.family.children.isEmpty
                            && cardExpansion.isExpanded(item.family.parent.id, host: item.owner.computerKey)
                    }
                ) { item in
                    let family = item.family
                    if family.children.isEmpty {
                        card(family.parent, hosted: item)
                    } else {
                        familyCard(family.parent, family.children, hosted: item)
                    }
                }
            } else {
                ForEach(section.families) { item in
                    Section { familyRows(item.family, owner: item.owner) }
                }
            }
        }
    }

    /// Chats · All, on the Chats tab (the Desk took All's place in the tab bar).
    private var scopePicker: some View {
        Picker("Show", selection: Binding(get: { page }, set: { new in withAnimation(.easeOut(duration: 0.2)) { scope?.wrappedValue = new.rawValue } })) {
            ForEach(scopes) { tab in
                Text(tab.title).tag(tab)
            }
        }
        .pickerStyle(.segmented)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(.bar)
        .accessibilityIdentifier("tab-scopes")
    }

    /// Nothing on this page (or nothing found).
    @ViewBuilder
    private var emptyPage: some View {
        if store.chatList != nil, groups.isEmpty {
            if search.isEmpty {
                ContentUnavailableView(page == .all ? "No Sessions" : "No \(page.title)", systemImage: page.icon(in: store),
                                       description: Text(page == .all ? "Hubs, projects and sessions from the Mac show up here." : page == .hubs ? "Hubs you make on the Mac show up here." :
                                                         page == .projects ? "Projects you open on the Mac show up here." :
                                                         "Chats outside a Hub or project show up here."))
            } else {
                ContentUnavailableView.search(text: search)
            }
        }
    }

    /// The same chats as the list, as cards two to a row under the same headings.
    /// A narrow iPad sidebar uses one readable card rather than squeezing two phone cards.
    /// Two to a row: the list is a phone's width, or a sidebar beside the session (about
    /// 330 points on a flat iPhone Duo, too narrow for 160-point cards to pair up).
    private var cardColumns: [GridItem] {
        [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)]
    }

    @ViewBuilder
    private var loadingStatus: some View {
        if !store.hasRefreshedChats, store.problem == nil {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(store.chatList == nil ? "Connecting to \(store.connection?.macName ?? "your Mac")…" : "Updating saved sessions…")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("session-load-status")
        }
    }

    private var cardExpansion: MobileCardFamilyExpansion { .shared }

    private enum CardGridItem: Identifiable {
        case single(Companion.ChatSummary)
        case family(Companion.ChatSummary, [Companion.ChatSummary])

        var id: UUID {
            switch self {
            case .single(let chat): return chat.id
            case .family(let parent, _): return parent.id
            }
        }
    }

    private var chatCards: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 18) {
                if let listSearchField { listSearchField }
                if allComputers, let hosts = store.hosts {
                    hostedChats(hosts, cards: true)
                } else {
                    loadingStatus
                    if let problem = store.problem { MobileProblemCard(problem, updated: store.chatsUpdatedAt) { await store.loadChats() } }
                    if let list = store.chatList {
                        if search.isEmpty, let pins = list.pins, !pins.isEmpty { MobilePinPills(pins: pins) }
                        emptyPage
                        ForEach(groups) { group in
                            VStack(alignment: .leading, spacing: 8) {
                                if showsHeader(group) { header(group).font(.footnote.weight(.semibold)).foregroundStyle(.secondary).textCase(.uppercase) }
                                let items: [CardGridItem] = Self.cardSegments(group.chats).flatMap { segment -> [CardGridItem] in
                                    switch segment {
                                    case .grid(let chats): return chats.map { .single($0) }
                                    case .family(let parent, let children): return [.family(parent, children)]
                                    }
                                }
                                MobileAdaptiveCardGrid(
                                    items: items,
                                    columns: cardColumns,
                                    spacing: 10,
                                    isFullWidth: { item in
                                        if case .family(let parent, _) = item {
                                            return cardExpansion.isExpanded(parent.id, host: store.computerKey)
                                        }
                                        return false
                                    }
                                ) { item in
                                    switch item {
                                    case .single(let chat):
                                        card(chat)
                                    case .family(let parent, let children):
                                        familyCard(parent, children)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .padding(16)
        }
        .background(Color(uiColor: .systemGroupedBackground))
    }

    private func card(_ chat: Companion.ChatSummary, embedded: Bool = false, hosted: HostedChatFamily? = nil) -> some View {
        let owner = hosted?.owner ?? store
        let thumbnail = hosted?.thumbnail ?? (page == .hubs || (page == .all && studioChatIDs.contains(chat.id)))
        return ChatCard(chat: chat, showsThumbnail: thumbnail,
                        selected: owner === detailOwner && sizeClass == .regular && selection == chat.id,
                        activity: sort == .active ? Self.activityLine(chat) : nil, embedded: embedded) { open(chat, on: owner) }
            .environment(owner)
            .contextMenu { chatActions(chat, on: owner) }
    }

    /// A session with its worktrees, work threads, sidequests, and Sidechats: collapsed to half
    /// width by default with live status badges, expanding to a full-width two-column card.
    private func familyCard(_ parent: Companion.ChatSummary, _ children: [Companion.ChatSummary], hosted: HostedChatFamily? = nil) -> some View {
        let owner = hosted?.owner ?? store
        let selected = owner === detailOwner && sizeClass == .regular && selection == parent.id
        let expanded = cardExpansion.isExpanded(parent.id, host: owner.computerKey)
        let childWaiting = children.contains(where: \.isWaitingOnYou)
        let childWorking = !owner.isStale && children.contains(where: \.isRunning)
        let ownerActivity = owner.chatList?.activity ?? []
        let childUnread = children.contains { child in
            ownerActivity.contains { $0.chatID == child.id && owner.seenReplies.isNew($0) }
        }
        let workingTint = children.first(where: \.isRunning).map { MobileConversationStyle.accent(for: $0.displayBackend) } ?? .secondary
        // A child waiting or working counts for the family; waiting-on-you always wins over the spinner.
        var shown = parent
        if childWaiting { shown.isWaitingOnYou = true }
        if children.contains(where: \.isRunning) { shown.isRunning = true }
        return MobileFamilyCard(
            parentID: parent.id,
            childCount: children.count,
            expanded: expanded,
            selected: selected,
            cornerRadius: 14,
            hasWaitingChild: childWaiting,
            hasWorkingChild: childWorking,
            hasUnreadChild: childUnread,
            workingTint: workingTint,
            accessibilityID: "family-\(parent.id.uuidString)",
            onToggle: { cardExpansion.toggle(parent.id, host: owner.computerKey) }
        ) {
            VStack(alignment: .leading, spacing: 0) {
                card(shown, embedded: true, hosted: hosted)
                if let subagents = shown.activeSubagents, !subagents.isEmpty {
                    MobileSubagentPills(tasks: subagents, backend: shown.displayBackend, stale: owner.isStale)
                        .padding(.horizontal, 9)
                        .padding(.bottom, 5)
                }
            }
        } nested: {
            MobileSidequestIcons(quests: children, fullWidth: true, open: { open($0, on: owner) })
        }
        .environment(owner)
    }

    /// "Show N more" under a family's first children, "Show less" once it's open.
    private func familyToggle(_ parent: Companion.ChatSummary, hidden: Int, expansion: MobileFamilyExpansion) -> AnyView? {
        let open = expansion.ids.contains(parent.id)
        guard hidden > 0 || open else { return nil }
        return AnyView(Button {
            withAnimation(.easeOut(duration: 0.2)) { expansion.toggle(parent.id) }
        } label: {
            Text(open ? "Show less" : "Show \(hidden) more").font(.subheadline.weight(.medium))
                .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading).contentShape(Rectangle())
        }
        .buttonStyle(.plain).foregroundStyle(Color.accentColor)
        .accessibilityIdentifier("family-toggle-\(parent.id.uuidString)"))
    }

    /// A group's chats as families: each top-level chat with the Sidechats and work threads
    /// listed under it (list mode puts each family in a card of its own).
    struct Family: Identifiable {
        let parent: Companion.ChatSummary
        let children: [Companion.ChatSummary]
        var first = false
        var id: UUID { parent.id }
    }
    static func families(_ chats: [Companion.ChatSummary]) -> [Family] {
        let byID = Dictionary(chats.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var children: [UUID: [Companion.ChatSummary]] = [:]
        for chat in chats { if let parent = nestingParent(chat, in: byID) { children[parent, default: []].append(chat) } }
        return chats.filter { nestingParent($0, in: byID) == nil }.enumerated().map { Family(parent: $1, children: children[$1.id] ?? [], first: $0 == 0) }
    }

    /// Cards in a group's order: a run of plain cards goes two to a row; a session whose
    /// worktrees, work threads, sidequests, or Sidechats are listed in the group becomes one
    /// card holding them.
    enum CardSegment: Identifiable {
        case grid([Companion.ChatSummary])
        case family(Companion.ChatSummary, [Companion.ChatSummary])
        var id: UUID {
            switch self {
            case .grid(let chats): chats[0].id
            case .family(let parent, _): parent.id
            }
        }
    }

    /// The top-level parent a chat sits inside, when that parent is in `byID`: worktrees,
    /// work threads, sidequests, and Sidechats (walking up so a worktree's child also folds
    /// into its project card).
    static func nestingParent(_ chat: Companion.ChatSummary, in byID: [UUID: Companion.ChatSummary]) -> UUID? {
        var current = chat
        var seen: Set<UUID> = [chat.id]
        while let id = current.nestedParentID, let parent = byID[id], seen.insert(id).inserted {
            if current.workOf != nil && parent.agentID != nil { break }
            if current.workSpaceLabel != nil,
               current.hubID != parent.hubID || current.threadFolder != parent.threadFolder {
                break
            }
            current = parent
        }
        return current.id == chat.id ? nil : current.id
    }

    static func cardSegments(_ chats: [Companion.ChatSummary]) -> [CardSegment] {
        let byID = Dictionary(chats.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var children: [UUID: [Companion.ChatSummary]] = [:]
        for chat in chats { if let parent = nestingParent(chat, in: byID) { children[parent, default: []].append(chat) } }
        var segments: [CardSegment] = [], run: [Companion.ChatSummary] = []
        for chat in chats where nestingParent(chat, in: byID) == nil {
            if let nested = children[chat.id] {
                if !run.isEmpty { segments.append(.grid(run)); run = [] }
                segments.append(.family(chat, nested))
            } else { run.append(chat) }
        }
        if !run.isEmpty { segments.append(.grid(run)) }
        return segments
    }

    /// Studios keep their own workspace selected; search can still find any Studio chat.
    private var studioGroups: [Companion.ChatGroup] {
        let all = (store.chatList?.groups ?? []).filter { $0.kind == .studio }.map { group -> Companion.ChatGroup in
            var copy = group
            copy.chats = group.chats.filter { $0.agentID == nil }
            return copy
        }
        // Tag sorting belongs to Projects; keep Studio identity and instructions intact.
        return sort == .tag ? filtered(all) : sorted(filtered(all))
    }

    /// A search shows every Studio's matches; otherwise the Studio you opened, or none (the
    /// Studios themselves show first).
    private var visibleStudios: [Companion.ChatGroup] {
        if !search.isEmpty { return studioGroups }
        return studioGroups.first { $0.id == selectedStudioID }.map { [$0] } ?? []
    }

    /// Every Studio as a card, to open one.
    private var studioIndex: some View {
        LazyVGrid(columns: cardColumns, spacing: 12) {
            ForEach(studioGroups) { group in
                StudioIndexCard(group: group) { withAnimation(.easeOut(duration: 0.2)) { selectedStudioID = group.id } }
            }
        }
    }

    private var studioWorkspace: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                if let listSearchField { listSearchField }
                loadingStatus
                if let problem = store.problem { MobileProblemCard(problem, updated: store.chatsUpdatedAt) { await store.loadChats() } }
                if let list = store.chatList {
                    if search.isEmpty {
                        if visibleStudios.isEmpty { studioIndex }
                        else {
                            Button { withAnimation(.easeOut(duration: 0.2)) { selectedStudioID = nil } } label: {
                                Label("All Studios", systemImage: "chevron.left").font(.subheadline.weight(.semibold))
                                    .frame(minHeight: 44).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain).foregroundStyle(Color.accentColor)
                            .accessibilityIdentifier("studios-index")
                        }
                    }
                    emptyPage
                    ForEach(visibleStudios) { group in
                        let studioFamilies = Self.families(group.chats)
                        VStack(alignment: .leading, spacing: 12) {
                            HStack {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(group.title).font(.title3.weight(.bold))
                                    Text("\(studioFamilies.count) session\(studioFamilies.count == 1 ? "" : "s")").font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                // A new session in this Studio (its instructions are under ⋯).
                                if let studio = group.studioID {
                                    Button {
                                        newChatDestination = MobileChatDestination(studio: studio)
                                    } label: {
                                        Image(systemName: "plus").font(.title3).frame(width: 44, height: 44)
                                    }
                                    .disabled(creatingChat)
                                    .accessibilityLabel("New session in \(group.title)")
                                    .accessibilityIdentifier("studio-new-session")
                                }
                            }
                            if search.isEmpty, let pins = group.pins, !pins.isEmpty { MobilePinPills(pins: pins) }
                            // Worktrees, work threads, sidequests, and Sidechats all nest inside their parent card/row.
                            if studioListMode {
                                LazyVStack(spacing: 0) {
                                    ForEach(studioFamilies) { family in
                                        VStack(alignment: .leading, spacing: 8) {
                                            ChatRow(chat: family.parent) { open(family.parent) }
                                                .contextMenu { chatActions(family.parent) }
                                            if !family.children.isEmpty {
                                                MobileSidequestIcons(quests: family.children, open: open)
                                                    .opacity(store.isStale ? 0.3 : 1)
                                                    .padding(.leading, 26)
                                            }
                                        }
                                        .padding(12)
                                        if family.id != studioFamilies.last?.id { Divider().padding(.leading, 38) }
                                    }
                                }
                                .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
                            } else {
                                MobileAdaptiveCardGrid(
                                    items: studioFamilies,
                                    columns: cardColumns,
                                    spacing: 10,
                                    isFullWidth: { family in
                                        !family.children.isEmpty && cardExpansion.isExpanded(family.parent.id, host: store.computerKey)
                                    }
                                ) { family in
                                    studioFamilyCard(family)
                                }
                            }
                        }
                    }
                }
            }
            .padding(16)
        }
        .background(Color(uiColor: .systemGroupedBackground))
    }

    @ViewBuilder
    private func studioFamilyCard(_ family: Family) -> some View {
        let chat = family.parent
        let selected = sizeClass == .regular && selection == chat.id
        if family.children.isEmpty {
            ChatCard(chat: chat, showsThumbnail: true, selected: selected,
                     isNew: isNewReply(chat)) { open(chat) }
                .contextMenu { chatActions(chat) }
        } else {
            let expanded = cardExpansion.isExpanded(chat.id, host: store.computerKey)
            let childWaiting = family.children.contains(where: \.isWaitingOnYou)
            let childWorking = !store.isStale && family.children.contains(where: \.isRunning)
            let childUnread = family.children.contains(where: isNewReply)
            let workingTint = family.children.first(where: \.isRunning).map { MobileConversationStyle.accent(for: $0.displayBackend) } ?? .secondary
            let shown = {
                var copy = chat
                if family.children.contains(where: \.isRunning) { copy.isRunning = true }
                if !copy.isRunning, childWaiting { copy.isWaitingOnYou = true }
                return copy
            }()
            MobileFamilyCard(
                parentID: chat.id,
                childCount: family.children.count,
                expanded: expanded,
                selected: selected,
                cornerRadius: 16,
                borderOpacity: 0.08,
                hasWaitingChild: childWaiting,
                hasWorkingChild: childWorking,
                hasUnreadChild: childUnread,
                workingTint: workingTint,
                accessibilityID: "family-\(chat.id.uuidString)",
                onToggle: { cardExpansion.toggle(chat.id, host: store.computerKey) }
            ) {
                ChatCard(chat: shown, showsThumbnail: true, selected: selected,
                         isNew: isNewReply(chat), embedded: true) { open(chat) }
                    .contextMenu { chatActions(chat) }
            } nested: {
                MobileSidequestIcons(quests: family.children, fullWidth: true, open: open)
            }
        }
    }

    private func isNewReply(_ chat: Companion.ChatSummary) -> Bool { isNewReply(chat, on: store) }
    private func isNewReply(_ chat: Companion.ChatSummary, on owner: MobileStore) -> Bool {
        (owner.chatList?.activity ?? []).contains { $0.chatID == chat.id && owner.seenReplies.isNew($0) }
    }

    private func header(_ group: Companion.ChatGroup) -> some View {
        HStack {
            Label(group.title, systemImage: group.id.contains("-tag-") ? "tag" : group.kind == .studio ? "paintpalette" : group.kind == .projects ? "star.square.fill" : "bubble.left.and.bubble.right")
            Spacer()
            if group.kind == .studio, group.studioID != nil {
                Button { editingStudio = group } label: { Image(systemName: "text.book.closed") }
                    .accessibilityLabel("\(group.title) instructions")
            }
        }
    }

    @ViewBuilder private func familyRows(_ family: Family, owner: MobileStore) -> some View {
        let visible = owner.chatExpansion.visible(family.children, of: family.parent.id)
        let toggle = familyToggle(family.parent, hidden: visible.hidden, expansion: owner.chatExpansion)
        let lastChild = visible.shown.last?.id
        listRow(ChatRow(chat: family.parent, activity: sort == .active ? Self.activityLine(family.parent) : nil) { open(family.parent, on: owner) }, family.parent, owner: owner,
                top: true, bottom: lastChild == nil && toggle == nil)
            .listRowInsets(sizeClass == .regular ? nil : compactInsets(leading: 0, top: true, bottom: lastChild == nil && toggle == nil))
        ForEach(visible.shown) { child in
            listRow(NestedChatRow(chat: child, parent: family.parent, compact: true) { open(child, on: owner) }, child, owner: owner,
                    top: false, bottom: child.id == lastChild && toggle == nil)
                .listRowInsets(sizeClass == .regular ? EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 8)
                               : compactInsets(leading: 20, top: false, bottom: child.id == lastChild && toggle == nil))
        }
        if let toggle {
            toggle.listRowInsets(sizeClass == .regular ? EdgeInsets(top: 0, leading: 48, bottom: 0, trailing: 8)
                                 : compactInsets(leading: 36, top: false, bottom: true))
                .listRowBackground(sizeClass == .regular ? nil : rowShape(top: false, bottom: true, selected: false))
                .listRowSeparator(sizeClass == .regular ? .automatic : .hidden)
        }
    }

    private var chatList: some View {
        List {
            if let listSearchField {
                listSearchField.listRowBackground(Color.clear).listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
            }
            if allComputers, let hosts = store.hosts {
                hostedChats(hosts, cards: false)
            } else {
                loadingStatus.listRowBackground(Color.clear)
                if let problem = store.problem {
                    MobileProblemCard(problem, updated: store.chatsUpdatedAt) { await store.loadChats() }
                        .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16)).listRowBackground(Color.clear).listRowSeparator(.hidden)
                }
                if let list = store.chatList {
                    if search.isEmpty, let pins = list.pins, !pins.isEmpty {
                        Section("Pins") { MobilePinPills(pins: pins) }
                    }
                    emptyPage.listRowBackground(Color.clear)
                    ForEach(groups) { group in
                        // Each family a card of its own: the session, then its Sidechats and work threads.
                        ForEach(Self.families(group.chats)) { family in
                        Section {
                            if family.first, search.isEmpty, let pins = group.pins, !pins.isEmpty {
                                MobilePinPills(pins: pins)
                            }
                            familyRows(family, owner: store)
                        } header: {
                            if family.first, showsHeader(group) {
                                HStack {
                                    Label(group.title, systemImage: group.kind == .studio ? "paintpalette" : group.kind == .projects ? "star.square.fill" : "bubble.left.and.bubble.right")
                                    Spacer()
                                    if group.kind == .studio {
                                        Button { editingStudio = group } label: { Image(systemName: "text.book.closed") }
                                            .accessibilityLabel("\(group.title) instructions")
                                    }
                                }
                            }
                        }
                        }
                    }
                }
            }
        }
    }

    private func registerRailMenu() {
        guard !railTab.isEmpty else { return }
        MobileRail.shared.setPageMenu(AnyView(pageMenuItems.environment(store)), in: railTab)
    }

    /// The page's ••• menu: in the bar over the list, and in the open Duo's rail (MobileRail).
    @ViewBuilder private var pageMenu: some View {
        Menu { pageMenuItems } label: {
            Image(systemName: "ellipsis")
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .accessibilityLabel(page == .hubs ? "Hub options" : "Connection")
    }

    /// The page's ⋯ items: its menu here, and the open Duo's rail menu (MobileRail).
    @ViewBuilder private var pageMenuItems: some View {
        connectionItems
        if showingChatterbox {
            Button { browsingProjects = true } label: { Label("Projects", systemImage: "folder") }
                .accessibilityIdentifier("menu-projects")
        } else if page == .hubs {
            // Wide, the list/cards buttons beside the search field do this.
            if sizeClass != .regular {
                Button { withAnimation { studioListMode.toggle() } } label: {
                    Label(studioListMode ? "Show as Cards" : "Show as List", systemImage: studioListMode ? "square.grid.2x2" : "list.bullet")
                }
            }
        } else {
            if page != .activity {
                Picker("Sort", selection: Binding(get: { sort }, set: { new in withAnimation(.easeOut(duration: 0.2)) { sortName = new.rawValue } })) {
                    ForEach(Sort.allCases) { Label($0.title, systemImage: $0.icon).tag($0) }
                }
            }
            if sizeClass != .regular {
                Button { withAnimation(.easeOut(duration: 0.2)) { showsCards.toggle() } } label: {
                    Label(showsCards ? "Show as List" : "Show as Cards", systemImage: showsCards ? "list.bullet" : "square.grid.2x2")
                }
            }
        }
    }

    @ViewBuilder
    private var connectionItems: some View {
        let enabled = MobileMenuPreferences.enabledSet(from: menuItemsRaw)
        if let hosts = store.hosts, hosts.paired.count > 1 {
            let summary = hosts.paired.map { mac -> String in
                let state = mac.problem != nil ? "Offline" : mac.hasRefreshedChats ? "Connected" : "Connecting…"
                return "\(mac.computerLabel) · \(state)"
            }.joined(separator: "\n")
            Text(summary)
        } else if store.connection != nil {
            Text("Connected to \(store.computerFullDisplayName)")
        }
        if enabled.contains(.agentBrowser) {
            Button {
                if let chat = selectedChat {
                    detailOwner.openAgentBrowser(for: chat.id)
                } else if page == .agents {
                    (store.hosts?.primaryStudioHost ?? store).openAgentBrowser()
                } else {
                    store.openAgentBrowser()
                }
            } label: { Label("Agent Browser", systemImage: "globe") }
                .accessibilityIdentifier("menu-browser")
        }
        Button { showingReports = true } label: { Label("Doodles", systemImage: "scribble.variable") }
            .accessibilityIdentifier("menu-reports")
        if enabled.contains(.automations) {
            Button { showingAutomations = true } label: { Label("Automations", systemImage: "clock.arrow.circlepath") }
                .accessibilityIdentifier("menu-automations")
        }
        if enabled.contains(.archived) {
            Button { showingArchive = true } label: { Label("Archived", systemImage: "archivebox") }
                .accessibilityIdentifier("menu-archived")
        }
        if enabled.contains(.secrets) {
            Button { menuSheet = .secrets } label: { Label("Secrets", systemImage: "key") }
                .accessibilityIdentifier("menu-secrets")
        }
        if enabled.contains(.notifications) {
            Button { menuSheet = .notifications } label: { Label("Notifications", systemImage: "bell") }
                .accessibilityIdentifier("menu-notifications")
        }
        if enabled.contains(.appearance) {
            Button { menuSheet = .appearance } label: { Label("Appearance", systemImage: "paintbrush") }
                .accessibilityIdentifier("menu-appearance")
        }
        if enabled.contains(.whatsNew) {
            Button { menuSheet = .whatsNew } label: { Label("What's New", systemImage: "sparkles") }
                .accessibilityIdentifier("menu-whats-new")
        }
        if enabled.contains(.screenshot) {
            Button {
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(250))
                    store.startFeedback()
                }
            } label: { Label("Screenshot to Chatterbox", systemImage: "camera.viewfinder") }
                .accessibilityIdentifier("menu-screenshot")
        }
        Button { showingSettings = true } label: { Label("Settings", systemImage: "gearshape") }
            .accessibilityIdentifier("menu-settings")
        if enabled.contains(.usage) {
            Button { store.showingUsage = true } label: { Label("Usage", systemImage: "gauge.with.dots.needle.50percent") }
                .accessibilityIdentifier("menu-usage")
        }
    }

    /// About the open session, as a column on its right: its sections, and Close.
    private func aboutColumnContent(_ chat: Companion.ChatSummary, owner: MobileStore) -> some View {
        let shown = history?.id == chat.id ? history?.detail : nil
        return ScrollView {
            MobileAboutPanel(summary: shown?.summary ?? chat, detail: shown, chats: owner.chatList?.groups.flatMap(\.chats) ?? [],
                             perform: { aboutColumn.send($0) }, sessionActions: true)
                .environment(owner)
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle("About")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { withAnimation(.snappy(duration: 0.25)) { aboutColumn.isOpen = false } } label: {
                    Label("Close", systemImage: "xmark")
                }
                .accessibilityIdentifier("about-column-close")
            }
        }
    }

    @ViewBuilder
    private var detail: some View {
        if let chat = selectedChat, let history, history.id == chat.id {
            let owner = detailOwner
            // NavigationSplitView supplies the detail navigation container. A nested
            // stack can retain the old detail or reset compact-column navigation.
            ChatDetailView(chat: chat, open: { open($0, on: owner) }, history: history, closeChat: closeChat)
                .id("\(owner.computerKey)-\(chat.id.uuidString)")
                .environment(owner)
                .onAppear {
                    if isSelected && isAppActive {
                        MobilePushNotifications.shared.readingChat = chat.id
                        MobilePushNotifications.shared.readingHost = owner.computerKey
                    }
                }
                .onDisappear {
                    if MobilePushNotifications.shared.readingChat == chat.id { MobilePushNotifications.shared.readingChat = nil }
                }
        } else {
            ContentUnavailableView {
                Label("Choose a Session", systemImage: "bubble.left.and.bubble.right")
            } description: {
                if let hosts = store.hosts, hosts.paired.count > 1 {
                    Text("Your sessions from \(hosts.paired.map(\.computerLabel).joined(separator: " and ")) are in the sidebar.")
                } else {
                    Text("Your sessions from \(store.connection?.macName ?? "your Mac") are in the sidebar.")
                }
            } actions: {
                // The list is a shelf here, and may be put away.
                if aboutColumn.listShelf, !aboutColumn.listShown {
                    Button("Show Sessions") { withAnimation(.snappy(duration: 0.25)) { aboutColumn.listShown = true } }
                        .accessibilityIdentifier("list-shelf-show")
                }
            }
        }
    }

    private var currentChatDestination: MobileChatDestination {
        // With no place picker, only use a destination the user actually opened.
        guard page == .hubs, search.isEmpty, let selectedHubID,
              let hub = store.hubList?.hubs.first(where: { $0.id == selectedHubID && !$0.isPlaybookView })
        else { return MobileChatDestination() }
        let space = hub.spaces.first { $0.id == selectedSpaceID }
        return MobileChatDestination(hub: hub.id, spaceFolder: space?.folder)
    }

    @ViewBuilder
    private var newChatMenu: some View {
        if page == .agents {
            Button { addingAgent = true } label: {
                Image(systemName: "plus")
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("New Agent")
            .accessibilityIdentifier("agents-add")
        } else {
            Button { newChatDestination = currentChatDestination } label: {
                Group {
                    if creatingChat { ProgressView().controlSize(.small) }
                    else { Image(systemName: "plus") }
                }
                .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("New Chat")
            .accessibilityHint("Touch and hold for chat options or a new project.")
            .contextMenu {
                Button { chatOptionsDestination = currentChatDestination } label: {
                    Label("Chat Options…", systemImage: "slider.horizontal.3")
                }
            }
            .disabled(creatingChat)
        }
    }

    private var mainDialogs: MobileMainDialogs {
        MobileMainDialogs(request: $mainRequest, archive: { archive($0, on: $1, asked: true) }, problem: $mainProblem)
    }

    private func setMain(_ chat: Companion.ChatSummary, on owner: MobileStore, _ main: Bool) {
        Task {
            do { try await owner.setSpaceMain(chat.id, main) } catch { mainProblem = error.localizedDescription }
        }
    }

    private func startMain(in hub: UUID, _ space: Companion.HubSpaceSummary, on owner: MobileStore) {
        guard !creatingChat else { return }
        creatingChat = true
        Task {
            defer { creatingChat = false }
            do {
                let detail = try await owner.newChat(in: nil, hub: hub, spaceFolder: space.folder, backend: nil, title: space.name, main: true)
                owner.pendingComposerFocus = detail.summary.id
                // Another Space or page may have been opened meanwhile.
                if page == .hubs, selectedSpaceID == space.id { showChat(detail.summary, initial: detail, on: owner) }
                await owner.loadChats(force: true)
                await owner.loadHubs(force: true)
            } catch { mainProblem = error.localizedDescription }
        }
    }

    /// `asked`: a main thread's question was already answered.
    private func archive(_ chat: Companion.ChatSummary, on owner: MobileStore? = nil, asked: Bool = false) {
        guard !chat.isMainChatterboxThread else { return }
        let target = owner ?? store
        if chat.isSpaceMain, !asked { mainRequest = .init(kind: .archive, chat: chat, owner: target); return }
        Task {
            _ = try? await target.setArchived(true, chat: chat.id)
            if selection == chat.id && detailOwner === target { closeChat() }
            await target.loadChats()
        }
    }

    private var openPlace: MobileOpenChat.Place? {
        guard let selection else { return nil }
        return .init(tab: railTab, computer: detailOwner.computerKey, chat: selection,
                     hub: page == .hubs ? selectedHubID : nil, space: page == .hubs ? selectedSpaceID : nil)
    }

    /// The chat that was open when iOS closed the app, from the copy on the phone until the Mac
    /// answers. Anything asked for meanwhile (an alert, a tap) comes first.
    private func reopen(_ place: MobileOpenChat.Place) async {
        func free() -> Bool {
            !Task.isCancelled && selection == nil && store.pendingChat == nil && MobilePushNotifications.shared.pendingChat == nil
        }
        guard place.tab == railTab, free(),
              let owner = store.hosts?.paired.first(where: { $0.computerKey == place.computer }) else { return }
        if page == .hubs, let hub = place.hub {
            selectedHubID = hub
            // Changing Hubs clears the Space.
            if let space = place.space {
                Task {
                    try? await Task.sleep(for: .milliseconds(300))
                    if selectedHubID == hub, selectedSpaceID == nil { selectedSpaceID = space }
                }
            }
        }
        var summary = (owner.chatList?.groups.flatMap(\.chats) ?? []).first { $0.id == place.chat }
            ?? owner.transcripts.load(place.chat)?.summary
        if summary == nil, case .detail(let detail)? = try? await owner.detail(place.chat, since: nil) { summary = detail.summary }
        guard let summary, free() else { return }
        var still = Transaction()
        still.disablesAnimations = true
        reopened = place.chat
        withTransaction(still) { showChat(summary, initial: nil, on: owner) }
    }

    /// Nothing open beside the list (on iPhone, back to the list), on the same page.
    private func closeChat() {
        if let selection, MobilePushNotifications.shared.readingChat == selection {
            MobilePushNotifications.shared.readingChat = nil
        }
        selection = nil
        selectedOwner = nil
        opened = nil
        history?.cancel()
        history = nil
        historyOwnerKey = nil
        compactColumn = .sidebar
    }

    private func showThreadList() {
        closeChat()
        if aboutColumn.listShelf { aboutColumn.listShown = true }
    }

    private func beginRename(_ chat: Companion.ChatSummary, on owner: MobileStore? = nil) {
        newTitle = chat.title
        renaming = OwnedChat(owner: owner ?? store, chat: chat)
    }

    private func rename(_ chat: Companion.ChatSummary, to title: String, on owner: MobileStore? = nil) {
        guard !title.isEmpty else { return }
        let target = owner ?? store
        Task {
            do {
                let result = try await target.rename(chat.id, to: title)
                if selection == chat.id && detailOwner === target {
                    opened = result.summary
                    history?.refresh(in: target, force: true)
                }
                await target.loadChats()
            } catch { managementError = error.localizedDescription }
        }
    }

    private func pin(_ chat: Companion.ChatSummary, _ pinned: Bool, on owner: MobileStore? = nil) {
        let target = owner ?? store
        Task {
            do { try await target.setPinned(chat.id, pinned) } catch { managementError = error.localizedDescription }
        }
    }

    /// A row in list mode, with the open session's tint, its menu and Archive on a swipe.
    private func listRow(_ content: some View, _ chat: Companion.ChatSummary, owner: MobileStore, top: Bool = true, bottom: Bool = true) -> some View {
        let regular = sizeClass == .regular
        return content.environment(owner)
            .listRowBackground(regular ? (owner === detailOwner && selection == chat.id ? AnyView(Color.primary.opacity(0.08)) : nil)
                               : AnyView(rowShape(top: top, bottom: bottom, selected: false, stale: owner.isStale)))
            .listRowSeparator(regular ? .automatic : .hidden)
            .contextMenu { chatActions(chat, on: owner) }
            .swipeActions(edge: .trailing) {
                if !chat.isMainChatterboxThread {
                    Button(role: .destructive) { archive(chat, on: owner) } label: { Label("Archive", systemImage: "archivebox") }
                }
            }
    }

    /// A row's part of its family's card on iPhone: rounded at the family's top and bottom
    /// only, 14 pt as the card view's cards.
    private func rowShape(top: Bool, bottom: Bool, selected: Bool, stale: Bool = false) -> some View {
        UnevenRoundedRectangle(topLeadingRadius: top ? 14 : 0, bottomLeadingRadius: bottom ? 14 : 0,
                               bottomTrailingRadius: bottom ? 14 : 0, topTrailingRadius: top ? 14 : 0, style: .continuous)
            .fill(selected ? Color.primary.opacity(0.08) : Color(uiColor: .secondarySystemGroupedBackground))
            .opacity(stale ? 0.3 : 1)
            // 16 pt from the screen's edges, and 10 pt below a family's last row.
            .padding(.horizontal, 16)
            .padding(.bottom, bottom ? 10 : 0)
    }

    /// A row's insets inside its block on iPhone: the block's 16 pt margin plus 12 pt padding,
    /// and room for the 10 pt gap under a family's last row.
    private func compactInsets(leading: CGFloat, top: Bool, bottom: Bool) -> EdgeInsets {
        EdgeInsets(top: top ? 12 : 8, leading: 28 + leading, bottom: bottom ? 22 : 8, trailing: 28)
    }

    @ViewBuilder private func chatActions(_ chat: Companion.ChatSummary, on owner: MobileStore? = nil) -> some View {
        let target = owner ?? store
        // Pins are the Mac's: worktrees, sidechats and work threads stay with their session there.
        if chat.worktreeBranch == nil, chat.sidechatOf == nil, chat.workOf == nil {
            Button { pin(chat, chat.pinnedRank == nil, on: target) } label: {
                Label(chat.pinnedRank == nil ? "Pin to Top" : "Unpin", systemImage: chat.pinnedRank == nil ? "pin" : "pin.slash")
            }
        }
        Button { beginRename(chat, on: target) } label: { Label("Rename", systemImage: "pencil") }
        if chat.canPromote == true {
            Button { promoting = OwnedPromotion(owner: target, target: .init(chat: chat, kind: .studio)) } label: { Label("Move to Studio…", systemImage: "paintpalette") }
                .disabled(chat.isRunning)
            Button { promoting = OwnedPromotion(owner: target, target: .init(chat: chat, kind: .project)) } label: { Label("Make Project…", systemImage: "folder.badge.plus") }
                .disabled(chat.isRunning)
        }
        MobileMainMenu(chat: chat, owner: target, ask: { mainRequest = $0 }, set: { setMain(chat, on: target, $0) })
        if !chat.isMainChatterboxThread {
            Button(role: .destructive) { archive(chat, on: target) } label: { Label("Archive", systemImage: "archivebox") }
        }
    }

    /// Opens a chat, even one the list doesn't show yet (a new, empty chat).
    /// The chat with this id in the current list (any page).
    private func summary(for id: UUID) -> Companion.ChatSummary? {
        store.chatList?.groups.lazy.flatMap(\.chats).first { $0.id == id }
    }

    private func open(_ chat: Companion.ChatSummary) {
        showChat(chat, initial: nil, on: store)
    }

    private func showChat(_ chat: Companion.ChatSummary, initial: Companion.ChatDetail?, on owner: MobileStore? = nil) {
        let target = owner ?? store
        // The browser is in the session's place: opening a session shows it.
        if let hosts = store.hosts, hosts.browserBesidePresentation != nil { hosts.dismissAgentBrowser() }
        if aboutColumn.listShown { withAnimation(.snappy(duration: 0.25)) { aboutColumn.listShown = false } }
        selectedOwner = target
        opened = chat
        selection = chat.id
        if history?.id != chat.id || historyOwnerKey != target.computerKey {
            history?.cancel()
            history = MobileChatHistory(id: chat.id, cache: target.transcripts)
            historyOwnerKey = target.computerKey
        }
        if let initial { history?.apply(initial) }
        else { history?.refresh(in: target, force: true) }
        compactColumn = .detail
    }

    /// Chats whose title, project, Studio, or latest line has every word searched for.
    private func filtered(_ groups: [Companion.ChatGroup]) -> [Companion.ChatGroup] {
        let words = search.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return groups }
        return groups.compactMap { group in
            var group = group
            group.chats = group.chats.filter { chat in
                let text = [chat.title, chat.project ?? "", chat.subtitle ?? "", group.title].joined(separator: " ")
                return words.allSatisfy { text.localizedStandardContains($0) }
            }
            return group.chats.isEmpty ? nil : group
        }
    }

    private var allChats: [Companion.ChatSummary] { store.chatList?.groups.flatMap(\.chats) ?? [] }

    private var selectedChat: Companion.ChatSummary? {
        guard let selection else { return nil }
        let owner = detailOwner
        return owner.chatList?.groups.lazy.flatMap(\.chats).first { $0.id == selection }
            ?? owner.chatList?.directoryExtras?.first { $0.id == selection }
            ?? (opened?.id == selection ? opened : nil)
    }
}

// MARK: - Chatterbox tab

private extension ChatListView {
    var chatterboxTarget: (owner: MobileStore, chat: Companion.ChatSummary)? {
        guard fixedPage == .projects else { return nil }
        return store.chatterboxProject
    }

    var chatterboxRoot: Companion.ChatSummary? { chatterboxTarget?.chat }

    var showingChatterbox: Bool { !browsingProjects && chatterboxTarget != nil }

    func chatterboxHome(_ root: Companion.ChatSummary, on owner: MobileStore) -> some View {
        // Resolve descendants across groups on the Mac that owns Chatterbox. Sidequests can be filed under Chats.
        let chats = (owner.chatList?.groups.flatMap(\.chats) ?? []).filter { $0.agentID == nil }
        let byID = Dictionary(chats.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let children = chats.filter { Self.nestingParent($0, in: byID) == root.id }
            .sorted { $0.updatedAt > $1.updatedAt }
        let sides = children.filter { $0.workOf == nil && $0.worktreeOf == nil && $0.sidequestOf == nil }
        let work = children.filter { $0.workOf != nil || $0.worktreeOf != nil || $0.sidequestOf != nil }
        return ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if !owner.hasRefreshedChats, owner.problem == nil {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(owner.chatList == nil ? "Connecting to \(owner.connection?.macName ?? "your Mac")…" : "Updating saved sessions…")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("session-load-status")
                }
                if let problem = owner.problem {
                    MobileProblemCard(problem, updated: owner.chatsUpdatedAt) { await owner.loadChats() }
                }
                mainThread(root, on: owner)
                threadRows("Sidechats", sides, on: owner)
                threadRows("Work & branches", work, on: owner)
                ChatterboxUsageStrip(active: isSelected && isAppActive && !owner.isStale)
                    .environment(owner)
                if let day = Changelog.days.first {
                    Button { menuSheet = .whatsNew } label: {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text("What’s New").font(.headline)
                                Spacer()
                                Text(day.title).font(.caption).foregroundStyle(.secondary)
                                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                            }
                            ForEach(day.changes.prefix(2), id: \.self) { change in
                                HStack(alignment: .firstTextBaseline, spacing: 8) {
                                    Image(systemName: "sparkle").font(.caption2).foregroundStyle(.secondary)
                                    Text(change).font(.subheadline).foregroundStyle(.secondary)
                                        .multilineTextAlignment(.leading).lineLimit(3)
                                }
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).accessibilityIdentifier("chatterbox-changes")
                }
                if let pins = owner.chatList?.pins, !pins.isEmpty { MobilePinPills(pins: pins).environment(owner) }
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .modifier(MobileSidechatPrompt(presented: $askingSidechat, creating: $creatingSidechat, parent: root.id) { chat in
            if isSelected && chatterboxRoot?.id == root.id { open(chat, on: owner) }
        })
        .environment(owner)
    }

    func mainThread(_ root: Companion.ChatSummary, on owner: MobileStore) -> some View {
        let accent = MobileConversationStyle.accent(for: root.displayBackend)
        let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
        return VStack(alignment: .leading, spacing: 12) {
            Button { open(root, on: owner) } label: {
                VStack(alignment: .leading, spacing: 9) {
                    HStack(spacing: 7) {
                        providerMark(root, size: 17)
                        Text(root.bedrockModel == nil ? Backend.label(root.backend) : "Bedrock")
                            .font(.subheadline.weight(.semibold)).foregroundStyle(accent)
                        if (store.hosts?.paired.count ?? 0) > 1 {
                            ComputerIcon(owner.defaultComputerLabel, displayName: owner.computerLabel)
                                .foregroundStyle(.secondary)
                        }
                        if let count = Self.activityLine(root) { ActivityLine(text: count) }
                        Spacer(minLength: 0)
                        threadStatus(root)
                    }
                    HStack {
                        Text("Main thread").font(.title2.bold())
                        Spacer()
                        Image(systemName: "arrow.up.right").font(.body.weight(.semibold)).foregroundStyle(.secondary)
                    }
                    if let text = root.subtitle, !text.isEmpty, text != root.title {
                        Text(text).font(.subheadline).foregroundStyle(.secondary).lineLimit(3)
                            .multilineTextAlignment(.leading)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain).accessibilityIdentifier("chat-\(root.id.uuidString)")
            .contextMenu { chatActions(root, on: owner) }
            if let tasks = root.activeSubagents, !tasks.isEmpty {
                MobileSubagentPills(tasks: tasks, backend: root.displayBackend, stale: owner.isStale)
            }
            if let pins = root.pins, !pins.isEmpty { MobilePinPills(pins: pins).environment(owner) }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { threadActions(root, on: owner) }
                VStack(spacing: 8) { threadActions(root, on: owner) }
            }
            .buttonStyle(.plain).font(.subheadline.weight(.semibold))
        }
        .padding(16)
        .background {
            shape.fill(Color(uiColor: .secondarySystemGroupedBackground))
                .overlay(shape.fill(LinearGradient(colors: [accent.opacity(0.14), .clear], startPoint: .topLeading, endPoint: .bottomTrailing)))
        }
        .overlay(shape.strokeBorder(accent.opacity(owner === detailOwner && selection == root.id ? 0.75 : 0.28)).allowsHitTesting(false))
        .opacity(owner.isStale ? 0.3 : 1)
    }

    @ViewBuilder func threadActions(_ root: Companion.ChatSummary, on owner: MobileStore) -> some View {
        Button { askingSidechat = true } label: {
            HStack(spacing: 5) {
                if creatingSidechat { ProgressView().controlSize(.small) } else { Image(systemName: "plus") }
                Text("Sidechat")
            }
            .fixedSize(horizontal: true, vertical: false)
            .frame(maxWidth: .infinity, minHeight: 44)
            .foregroundStyle(Color(uiColor: .systemBackground))
            .background(Color.primary, in: RoundedRectangle(cornerRadius: 12))
        }
        .disabled(creatingSidechat || owner.isStale)
        .accessibilityLabel("New Sidechat").accessibilityIdentifier("chatterbox-new-sidechat")
        Button { pasteToMainThread(root, on: owner) } label: {
            Label("Paste", systemImage: "doc.on.clipboard")
                .fixedSize(horizontal: true, vertical: false)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
        }
        .accessibilityLabel("Paste clipboard to Main thread").accessibilityIdentifier("chatterbox-feedback")
    }

    private func pasteToMainThread(_ root: Companion.ChatSummary, on owner: MobileStore) {
        owner.pasteClipboard(into: root.id)
        open(root, on: owner)
    }

    @ViewBuilder func threadRows(_ title: String, _ chats: [Companion.ChatSummary], on owner: MobileStore) -> some View {
        if !chats.isEmpty {
            VStack(alignment: .leading, spacing: 9) {
                HStack {
                    Text(title).font(.headline)
                    Text("\(chats.count)").font(.subheadline).foregroundStyle(.secondary)
                }
                ForEach(chats) { chat in
                    Button { open(chat, on: owner) } label: {
                        HStack(spacing: 10) {
                            providerMark(chat, size: 18)
                                .frame(width: 34, height: 34)
                                .background(MobileConversationStyle.accent(for: chat.displayBackend).opacity(0.12),
                                            in: RoundedRectangle(cornerRadius: 10))
                            VStack(alignment: .leading, spacing: 4) {
                                Text(chat.worktreeBranch ?? chat.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                                if let text = chat.subtitle, text != chat.title, !text.isEmpty {
                                    Text(text).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                }
                            }
                            Spacer(minLength: 0)
                            threadStatus(chat)
                        }
                        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                        .background(owner === detailOwner && selection == chat.id && sizeClass == .regular ? Color.accentColor.opacity(0.15) :
                                      Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .opacity(owner.isStale ? 0.3 : 1)
                    .accessibilityIdentifier("chat-\(chat.id.uuidString)")
                    .contextMenu { chatActions(chat, on: owner) }
                }
            }
        }
    }

    func providerMark(_ chat: Companion.ChatSummary, size: CGFloat) -> some View {
        let image = chat.worktreeBranch != nil ? Image(systemName: "arrow.triangle.branch") :
            chat.bedrockModel != nil ? Image(systemName: "cloud.fill") :
            Image((Backend(rawValue: chat.backend) ?? .claude).iconName)
        return image.resizable().scaledToFit().frame(width: size, height: size)
            .foregroundStyle(MobileConversationStyle.accent(for: chat.displayBackend))
    }

    @ViewBuilder func threadStatus(_ chat: Companion.ChatSummary) -> some View {
        if let count = chat.queuedCount, count > 0 { MobileQueuedBadge(count: count, isRunning: chat.isRunning) }
        if chat.isWaitingOnYou {
            Image(systemName: "exclamationmark.circle.fill").foregroundStyle(Color.attention).accessibilityLabel("Needs you")
        } else if chat.isRunning {
            MobileWorkingMark().accessibilityLabel("Working")
        } else {
            if isNewReply(chat) { Circle().fill(.blue).frame(width: 8, height: 8).accessibilityLabel("New reply") }
            TimelineView(.periodic(from: .now, by: 60)) { time in
                Text(ChatCard.shortAge(since: chat.updatedAt, now: time.date))
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary).fixedSize()
            }
        }
    }
}

/// Read the same snapshot as Usage. Opening the tab never forces a provider refresh.
private struct ChatterboxUsageStrip: View {
    @Environment(MobileStore.self) private var store
    let active: Bool
    @State private var usage: Companion.Usage?

    var body: some View {
        Button { store.showingUsage = true } label: {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Usage remaining").font(.headline)
                    Spacer()
                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                }
                HStack(spacing: 12) {
                    meter(.claude, usage?.claude)
                    meter(.codex, usage?.codex)
                    meter(.gemini, usage?.gemini)
                }
                .padding(14)
                .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityIdentifier("chatterbox-usage")
        .task(id: active && !store.showingUsage) {
            guard active, !store.showingUsage else {
                if !active { usage = nil }
                return
            }
            while !Task.isCancelled {
                let latest = try? await store.usage()
                guard !Task.isCancelled else { return }
                usage = latest
                do { try await Task.sleep(for: .seconds(60)) } catch { return }
            }
        }
    }

    private func meter(_ backend: Backend, _ windows: [Companion.Usage.Window]?) -> some View {
        let color = MobileConversationStyle.accent(for: backend.rawValue)
        let left = windows?.filter { ($0.resetsAt ?? .distantFuture) > Date() }
            .compactMap(\.fraction).filter(\.isFinite).max().map { max(0, min(1, 1 - $0)) }
        let percent = left.map { "\(Int(($0 * 100).rounded()))%" } ?? "—"
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                Image(backend.iconName).resizable().scaledToFit().frame(width: 13, height: 13).foregroundStyle(color)
                Text(backend.label).font(.caption.weight(.medium)).lineLimit(1).minimumScaleFactor(0.8)
            }
            Text(percent).font(.headline.monospacedDigit())
            ProgressView(value: left ?? 0).tint((left ?? 1) <= 0.1 ? .orange : color)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(backend.label + (left == nil ? " unavailable" : " " + percent + " left"))
    }
}

extension View {
    /// The closed Duo centers its principal item 10 points to the right of the
    /// content column. Align the label with the 16-point list inset while keeping
    /// the trailing icons and their full hit areas clear of the system rail.
    func closedDuoHeader(width: CGFloat) -> some View {
        padding(.leading, -10).frame(width: width > 160 ? width - 32 : nil)
    }
}

/// The home card, conversation menu and About panel all name a sidechat before creating it.
struct MobileSidechatPrompt: ViewModifier {
    @Binding var presented: Bool
    @Binding var creating: Bool
    let parent: UUID
    let open: (Companion.ChatSummary) -> Void
    @Environment(MobileStore.self) private var store
    @State private var name = ""
    @State private var problem: String?

    private var title: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    func body(content: Content) -> some View {
        content
            .alert("New Sidechat", isPresented: $presented) {
                TextField("Thread name", text: $name)
                    .accessibilityIdentifier("sidechat-name")
                Button("Cancel", role: .cancel) { name = "" }
                Button("Create") { create() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(title.isEmpty || creating)
            }
            .alert("Couldn’t start sidechat", isPresented: Binding(
                get: { problem != nil }, set: { if !$0 { problem = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: { Text(problem ?? "") }
    }

    private func create() {
        let requestedTitle = title
        guard !creating, !requestedTitle.isEmpty else { return }
        creating = true
        Task {
            defer { creating = false }
            do {
                let result = try await store.startSidechat(of: parent, title: requestedTitle)
                name = ""
                open(result.summary)
            } catch {
                problem = error.localizedDescription
            }
        }
    }
}

/// Use the same search and dismissal order in lists, conversations, and the Desk.
/// Wait until the sheet has closed before changing a navigation column or tab.
struct MobileThreadSearchButton: View {
    let open: (Companion.ChatSummary) -> Void
    var openOnHost: ((Companion.ChatSummary, MobileStore) -> Void)? = nil
    @Environment(MobileStore.self) private var store
    @State private var presented = false
    @State private var selection: (Companion.ChatSummary, MobileStore)?

    var body: some View {
        Button { presented = true } label: {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(.primary)
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Global search")
        .accessibilityHint("Search active and archived threads across all tabs")
        .accessibilityIdentifier("chatterbox-search")
        .sheet(isPresented: $presented, onDismiss: {
            if let (chat, owner) = selection {
                selection = nil
                if let openOnHost { openOnHost(chat, owner) }
                else { open(chat) }
            }
        }) {
            MobileGlobalSearch(allHosts: openOnHost != nil) { chat, owner in
                selection = (chat, owner)
            }
            .environment(store)
        }
        .onChange(of: store.dismissSheetsToken) {
            selection = nil
            presented = false
        }
    }
}

/// Search all available summaries, independently of the current tab and project filter.
/// Only the archive needs a network request, so active matches stay available offline.
private struct MobileGlobalSearch: View {
    let allHosts: Bool
    @Environment(MobileStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @FocusState private var focused: Bool
    @State private var indexed: [Match] = []
    @State private var archiveQuery = ""
    @State private var archived: [ArchivedMatch] = []
    @State private var archiveFailed = false
    let pick: (Companion.ChatSummary, MobileStore) -> Void

    private struct Match: Identifiable {
        let owner: MobileStore
        let chat: Companion.ChatSummary
        let place: String
        let haystack: String
        var id: String { "\(owner.computerKey)-\(chat.id.uuidString)" }
    }

    private struct ArchivedMatch: Identifiable {
        let owner: MobileStore
        let chat: Companion.ChatSummary
        var id: String { "\(owner.computerKey)-\(chat.id.uuidString)" }
    }

    private var searchedStores: [MobileStore] {
        guard allHosts, let paired = store.hosts?.paired, paired.count > 1 else { return [store] }
        return paired
    }

    private var showsComputerIcon: Bool { searchedStores.count > 1 }

    private var revisionsKey: String {
        searchedStores.map { "\($0.computerKey):\($0.chatListRevision)" }.joined(separator: "|")
    }

    private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Precomputes deduplicated, recency-sorted search entries once per chat list update
    /// so typing filters in-memory strings without rebuilding parent maps or re-sorting.
    private func rebuildIndex() {
        var matches: [Match] = []
        for owner in searchedStores {
            let groups = owner.chatList?.groups ?? []
            let parents = Dictionary(groups.flatMap(\.chats).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            var seen = Set<UUID>()
            for group in groups {
                for chat in group.chats where seen.insert(chat.id).inserted {
                    let parent = chat.nestedParentID.flatMap { parents[$0] }
                    let location = [chat.hubName ?? group.title, chat.spaceName, parent?.title]
                        .compactMap { $0 }.joined(separator: " › ")
                    let text = [chat.title, chat.project, chat.subtitle, location, chat.worktreeBranch,
                                chat.threadFolder, parent?.project, chat.tags?.joined(separator: " "),
                                showsComputerIcon ? owner.computerLabel : nil]
                        .compactMap { $0 }.joined(separator: " ")
                    matches.append(Match(owner: owner, chat: chat, place: location, haystack: text))
                }
            }
        }
        indexed = matches.sorted { $0.chat.updatedAt > $1.chat.updatedAt }
    }

    private func filteredActive(_ queryTerm: String) -> [Match] {
        guard !queryTerm.isEmpty else { return Array(indexed.prefix(12)) }
        let words = queryTerm.split(whereSeparator: \.isWhitespace).map(String.init)
        return indexed.filter { entry in
            words.allSatisfy { entry.haystack.localizedStandardContains($0) }
        }
    }

    var body: some View {
        let current = term
        let active = filteredActive(current)
        let pending = archiveQuery != current
        VStack(spacing: 12) {
            HStack {
                Text("Global search").font(.title2.bold())
                Spacer()
                Button("Done") { dismiss() }.accessibilityIdentifier("global-search-done")
            }
            .padding(.top, 20).padding(.horizontal)
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField(showsComputerIcon ? "Search all Macs" : "Search all sessions", text: $query)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .focused($focused).submitLabel(.search)
                    .accessibilityIdentifier("global-search-field")
                if !query.isEmpty {
                    Button { query = ""; focused = true } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .accessibilityLabel("Clear search")
                }
            }
            .padding(.horizontal, 12).frame(minHeight: 44)
            .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
            .padding(.horizontal)
            List {
                if !active.isEmpty {
                    Section(current.isEmpty ? "Recent sessions" : "Active sessions") {
                        ForEach(active) { match in
                            result(match.chat, owner: match.owner, place: match.place)
                        }
                    }
                }
                if !current.isEmpty {
                    if pending {
                        ProgressView("Searching archives…").controlSize(.small)
                    } else if archiveFailed {
                        Text("Couldn’t search archived sessions.").foregroundStyle(.secondary)
                    } else if !archived.isEmpty {
                        Section("Archived") {
                            ForEach(archived) { item in
                                result(item.chat, owner: item.owner, place: item.chat.project ?? "Archived")
                            }
                        }
                    } else if active.isEmpty {
                        ContentUnavailableView.search(text: current).listRowBackground(Color.clear)
                    }
                }
            }
            .listStyle(.insetGrouped).contentMargins(.top, 0, for: .scrollContent)
            .scrollDismissesKeyboard(.interactively)
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .onAppear { focused = true }
        .onChange(of: revisionsKey, initial: true) { rebuildIndex() }
        .task(id: current) {
            archived = []
            archiveFailed = false
            archiveQuery = ""
            guard !current.isEmpty else { return }
            do {
                try await Task.sleep(for: .milliseconds(300))
                let targets = searchedStores
                let query = current
                var collected: [ArchivedMatch] = []
                var anySuccess = false
                await withTaskGroup(of: (Int, [Companion.ChatSummary]?).self) { group in
                    for (idx, owner) in targets.enumerated() {
                        group.addTask { @MainActor in
                            (idx, try? await owner.archivedChats(matching: query))
                        }
                    }
                    for await (idx, results) in group {
                        if let results {
                            anySuccess = true
                            let owner = targets[idx]
                            collected.append(contentsOf: results.map { ArchivedMatch(owner: owner, chat: $0) })
                        }
                    }
                }
                try Task.checkCancellation()
                if anySuccess {
                    archived = collected.sorted { $0.chat.updatedAt > $1.chat.updatedAt }
                } else {
                    archiveFailed = true
                }
            } catch {
                guard !Task.isCancelled else { return }
                archiveFailed = true
            }
            archiveQuery = current
        }
    }

    private func result(_ chat: Companion.ChatSummary, owner: MobileStore, place: String) -> some View {
        Button { pick(chat, owner); dismiss() } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 5) {
                    if showsComputerIcon { ComputerIcon(owner.defaultComputerLabel, displayName: owner.computerLabel) }
                    Text(place).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Text(chat.title).font(.body.weight(.semibold)).lineLimit(2)
                if let preview = chat.subtitle, !preview.isEmpty, preview != chat.title {
                    Text(preview).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .multilineTextAlignment(.leading).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("global-result-\(chat.id.uuidString)")
    }
}
