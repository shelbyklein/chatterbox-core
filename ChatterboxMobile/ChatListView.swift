import SwiftUI

/// The Mac's chats on three pages, like the Mac's Home: Projects, Studios, and other Chats.
/// On iPad the open chat sits beside them; on iPhone it opens over them.
struct ChatListView: View {
    enum Page: String, CaseIterable, Identifiable {
        /// In this order in the tab bar. Activity: live sessions and unread replies. All:
        /// every non-Agent session at once, newest first.
        case activity, projects, studios, chats, agents, all
        var id: String { rawValue }
        var title: String { rawValue.capitalized }
        var icon: String {
            switch self {
            case .all: "tray.full"
            case .activity: "waveform.path"
            case .projects: "star.square.fill"
            case .studios: "paintpalette"
            case .chats: "bubble.left.and.bubble.right"
            case .agents: "person.2"
            }
        }
        /// The one kind of group the page lists (All and Activity list every non-Agent / all kind).
        var kind: Companion.ChatGroup.Kind {
            switch self {
            case .projects: .projects
            case .studios: .studio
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
            case .studio: .studios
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
    /// Opens the Desk (optionally pre-filtered to a scope) from the Agents tab.
    var onOpenDesk: ((Companion.DeskTagFilter) -> Void)? = nil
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
    @AppStorage("mobileChatListPage") private var pageName = Page.projects.rawValue
    private var page: Page { fixedPage ?? Page(rawValue: pageName) ?? .projects }
    @Environment(\.scenePhase) private var scenePhase
    /// Reliable foreground state from UIApplication (scenePhase can go stale on the Duo).
    private var isAppActive: Bool {
        MobileAppState.shared.isActive || (!MobileAppState.shared.isBackground && scenePhase == .active)
    }
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.railTab) private var railTab
    /// The list's own search field, at the top of what scrolls so it aligns cleanly with the cards.
    private var listSearchField: AnyView? {
        let cards = page == .studios ? Binding(get: { !studioListMode }, set: { studioListMode = !$0 }) : $showsCards
        return AnyView(HStack(spacing: 10) {
            ListSearchField(text: $search, prompt: fixedPage.map { "Search \($0.title)" } ?? "Search sessions")
            if sizeClass == .regular, page != .agents {
                // List or cards, here on the open Duo instead of in the ⋯ menu (Shelby, 2026-11-20).
                ListLayoutToggle(cards: cards)
            }
        })
    }
    /// Settings: Notifications, Appearance and Unpair, in one sheet.
    @State private var showingSettings = false
    @State private var menuSheet: MobileMenuOption?
    @State private var showingAutomations = false
    /// A run's session picked in Automations: opened once the sheet has closed.
    @State private var automationPick: UUID?
    @State private var startingNewChat = false
    @State private var addingAgent = false
    @State private var newChatStudio: UUID?
    @State private var selection: UUID?
    /// The chat that's open, kept if it drops out of the list (archived on the Mac).
    @State private var opened: Companion.ChatSummary?
    /// Requests outlive transient detail views during split-view navigation.
    @State private var history: MobileChatHistory?
    /// The active fold in this list's coordinates; nil while the device is flat.
    @State private var division: CGRect?
    /// Native collapse/navigation state is used only by the closed-phone layout.
    @State private var columns = NavigationSplitViewVisibility.all
    @State private var compactColumn = NavigationSplitViewColumn.sidebar
    @State private var search = ""
    /// The Studio whose instructions are open.
    @State private var editingStudio: Companion.ChatGroup?
    @State private var selectedStudioID: String?
    @State private var renaming: Companion.ChatSummary?
    @State private var promoting: ChatPromotionTarget?
    @State private var newTitle = ""
    @State private var managementError: String?
    @State private var showingArchived = false
    /// The archived session picked in Archived, opened once its sheet closes.
    @State private var archivedPick: Companion.ChatSummary?
    /// Wide (an iPad, an open iPhone Duo): About this thread is a column on the right, beside the
    /// conversation, opened from the About button on the session's bar (or its title).
    @State private var aboutColumn = MobileAboutColumn()
    /// The thread peeked at in that column, kept current like the open one.
    @State private var peekHistory: MobileChatHistory?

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
                    NavigationStack { configuredSidebar.background(SafeAreaToOwnFrame().allowsHitTesting(false)) }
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
                    configuredSidebar
                        .navigationSplitViewColumnWidth(min: 320, ideal: 380, max: 460)
                } detail: {
                    detail
                }
                .navigationSplitViewStyle(.balanced)
            }
        }
        .background { SessionDivisionProbe(division: $division).allowsHitTesting(false) }
        .sheet(isPresented: $showingAutomations, onDismiss: {
            if let id = automationPick { automationPick = nil; MobilePushNotifications.shared.pendingChat = id }
        }) { MobileAutomationsView { automationPick = $0 }.environment(store) }
        .sheet(isPresented: $startingNewChat) {
            MobileNewChatSheet(studios: newChatStudios, start: { open($0.summary) }, studio: newChatStudio,
                               newProject: newChatStudio == nil && page == .projects).environment(store)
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
                    ChangelogList()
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
            showingAutomations = false
            showingArchived = false
            startingNewChat = false
            addingAgent = false
            editingStudio = nil
            promoting = nil
            menuSheet = nil
        }
        // This tab's ⋯ menu for the open Duo's rail (MobileRail.swift), kept current as the
        // page, its Studio, its layout or its menu preferences change.
        .onAppear { registerRailMenu() }
        .onChange(of: "\(page)|\(isSelected)|\(showsCards)|\(studioListMode)|\(visibleStudios.first?.id ?? "")|\(menuItemsRaw)") { registerRailMenu() }
        .sheet(isPresented: $showingArchived, onDismiss: {
            if let chat = archivedPick { archivedPick = nil; open(chat) }
        }) { MobileArchivedSheet { archivedPick = $0 }.environment(store) }
        .task(id: "\(MobilePushNotifications.shared.pendingChat?.uuidString ?? "")|\(isAppActive)|\(fixedPage?.rawValue ?? "")|\(isSelected)") {
            guard let id = MobilePushNotifications.shared.pendingChat, fixedPage == nil || isSelected else { return }
            await store.loadChats()
            guard !Task.isCancelled, MobilePushNotifications.shared.pendingChat == id else { return }
            if let fixedPage {
                // The tab on screen opens it when it's the chat's own tab (ChatterboxTabs goes
                // there), or Activity/All.
                let group = store.chatList?.groups.first { $0.chats.contains { $0.id == id } }
                let isAgent = group?.kind == .agents
                    || group?.chats.first(where: { $0.id == id })?.agentID != nil
                    || store.latestDesk?.agents?.contains(where: { $0.sessionID == id }) == true
                let home: Page = isAgent ? .agents : Page.home(for: group?.kind)
                guard fixedPage == .activity || (fixedPage == .all && !isAgent) || fixedPage == home else { return }
            }
            if let chat = allChats.first(where: { $0.id == id }) {
                open(chat); MobilePushNotifications.shared.pendingChat = nil
            } else if let result = try? await store.detail(id, since: nil), case .detail(let detail) = result {
                open(detail.summary); MobilePushNotifications.shared.pendingChat = nil
            }
        }
        .sheet(item: $promoting) { target in
            ChatPromotionSheet(target: target) { result in open(result.summary); history?.apply(result) }
        }
        .alert("Rename Session", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } }), presenting: renaming) { chat in
            TextField("Name", text: $newTitle)
            Button("Rename") { rename(chat, to: newTitle.trimmingCharacters(in: .whitespacesAndNewlines)) }
                .disabled(newTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("Cancel", role: .cancel) { renaming = nil }
        }
        .alert("Couldn't rename session", isPresented: Binding(get: { managementError != nil }, set: { if !$0 { managementError = nil } })) {
            Button("OK", role: .cancel) { managementError = nil }
        } message: { Text(managementError ?? "") }
        .onChange(of: isAppActive) { _, active in
            if active {
                if fixedPage == nil || isSelected {
                    Task { await store.loadChats(force: true) }
                }
                history?.refresh(in: store, force: true)
                Task { await MobilePushNotifications.shared.refreshPermission() }
            } else if let selection, MobilePushNotifications.shared.readingChat == selection {
                MobilePushNotifications.shared.readingChat = nil
            }
        }
        .onChange(of: isSelected) { _, selected in
            if selected, isAppActive {
                if let selection { MobilePushNotifications.shared.readingChat = selection }
            } else if let selection, MobilePushNotifications.shared.readingChat == selection {
                MobilePushNotifications.shared.readingChat = nil
            }
        }
        // Keep request ownership in the stable navigation parent. A detail view can
        // appear without its lifecycle tasks restarting after Back or a column change.
        .task(id: isAppActive) {
            guard isAppActive else { return }
            while !Task.isCancelled {
                if selection != nil { await history?.refresh(in: store).value }
                do { try await Task.sleep(for: .seconds(history?.detail?.summary.isRunning == true ? 1.2 : 4)) }
                catch { return }
            }
        }
        // Keeps the list current while it's on screen.
        .task(id: isAppActive) {
            guard isAppActive else { return }
            while !Task.isCancelled {
                await store.loadChats()
                #if DEBUG
                // Simulator tests: open the first chat.
                if selection == nil, ProcessInfo.processInfo.environment["CHATTERBOX_TEST_OPEN"] != nil,
                   let first = allChats.first { open(first) }
                #endif
                try? await Task.sleep(for: .seconds(4))
            }
        }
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
                NavigationStack { configuredSidebar }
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
            if let id { if peekHistory?.id != id { peekHistory?.cancel(); peekHistory = MobileChatHistory(id: id) }; peekHistory?.refresh(in: store, force: true) }
            else { peekHistory?.cancel(); peekHistory = nil }
        }
        // A peek stays live while it's shown.
        .task(id: "\(aboutColumn.peek?.id.uuidString ?? "")|\(isAppActive)") {
            guard aboutColumn.peek != nil, isAppActive else { return }
            while !Task.isCancelled {
                await peekHistory?.refresh(in: store).value
                do { try await Task.sleep(for: .seconds(peekHistory?.detail?.summary.isRunning == true ? 1.2 : 4)) } catch { return }
            }
        }
    }

    /// The height of a session's navigation bar, which a slid-over column leaves uncovered.
    static let conversationBarHeight: CGFloat = 54

    /// The right-hand column: a peeked thread, or About.
    @ViewBuilder private func rightColumn(_ chat: Companion.ChatSummary) -> some View {
        Group {
            if let peek = aboutColumn.peek, let peekHistory, peekHistory.id == peek.id {
                NavigationStack {
                    ChatDetailView(chat: peek, open: open, history: peekHistory, closeChat: { aboutColumn.peek = nil })
                        .id(peek.id)
                        .toolbar {
                            ToolbarItem(placement: .topBarLeading) {
                                Button { aboutColumn.peek = nil } label: { Label("About", systemImage: "chevron.backward") }
                                    .accessibilityIdentifier("peek-back")
                            }
                            ToolbarItem(placement: .topBarTrailing) {
                                Button { let full = peek; aboutColumn.peek = nil; open(full) } label: {
                                    Label("Open in Full", systemImage: "arrow.up.left.and.arrow.down.right")
                                }
                                .accessibilityIdentifier("peek-open-full")
                            }
                        }
                }
                .accessibilityIdentifier("peekColumn")
            } else {
                NavigationStack { aboutColumnContent(chat) }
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

    /// Shared list controls; only the surrounding navigation changes on a closed phone. The bar
    /// holds the list's tools (•••, Feedback, New Chat); an open session's bar holds its own.
    private var configuredSidebar: some View {
        let useWideHeader = sizeClass == .regular || MobileRail.shared.isDrawn
        return sidebar
            .safeAreaInset(edge: .top, spacing: 0) {
                if fixedPage == nil { pagePicker } else if scopes.count > 1, scope != nil { scopePicker }
            }
            .navigationTitle(fixedPage?.title ?? store.connection?.macName ?? "Chatterbox")
            .navigationBarTitleDisplayMode(.inline)
            .refreshable { await store.loadChats(force: true) }
            // Wide, our own field at the top of the column: iOS's sidebar search is a button that
            // opened into a field running off the column's left edge (Shelby, 2026-11-20), and
            // the bar's drawer stopped short of the column. Narrow, iOS's drawer.
            .modifier(ListSearch(wide: sizeClass == .regular, text: $search, prompt: fixedPage.map { "Search \($0.title)" } ?? "Search sessions"))
            // Wide layouts (open Duo in both landscape and portrait, iPad): use our own flat
            // 54pt header matching the chat bar so the page title stays left-aligned and toolbar
            // buttons never crowd into a centered iOS pill.
            .modifier(WideListHeader(on: useWideHeader) {
                HStack(spacing: 6) {
                    pageTitle
                    Spacer(minLength: 8)
                    if let onOpenDesk {
                        Button { onOpenDesk(.all) } label: {
                            Image(systemName: "lamp.desk")
                                .font(.system(size: 17, weight: .medium))
                                .frame(width: 34, height: 34)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Open Desk")
                        .accessibilityIdentifier("agents-open-desk")
                    }
                    newChatMenu
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(.primary)
                        .frame(width: 34, height: 34)
                        .contentShape(Rectangle())
                    if !MobileRail.shared.isDrawn {
                        pageMenu
                            .font(.system(size: 18, weight: .medium))
                            .foregroundStyle(.primary)
                            .frame(width: 34, height: 34)
                            .contentShape(Rectangle())
                    }
                }
            })
            .sheet(item: $editingStudio) { group in
                if let id = group.studioID {
                    StudioInstructionsEditor(title: group.title, studio: id, initial: group.instructions ?? "")
                }
            }
            .toolbar {
                // Sort and layout live in the menu, so the bar keeps to three buttons:
                // on a closed iPhone Duo it runs down the side, and more would push
                // New Chat into an overflow menu.
                if !useWideHeader {
                    ToolbarItem(placement: .topBarTrailing) { pageMenu }
                    // New Chat beside the title, in the title's own place: on a closed iPhone Duo
                    // every bar button (leading or trailing) runs down the side rail, leaving the
                    // title row empty; this one stays up top, by the page's name.
                    // The name is a control of its own that does nothing: with New Chat the only
                    // control in the item, iOS made the whole item New Chat, name included.
                    ToolbarItem(placement: .principal) {
                        HStack(spacing: 10) {
                            pageTitle
                            if let onOpenDesk {
                                Button { onOpenDesk(.all) } label: {
                                    Image(systemName: "lamp.desk")
                                        .font(.system(size: 15, weight: .medium))
                                        .foregroundStyle(.primary)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Open Desk")
                                .accessibilityIdentifier("agents-open-desk")
                            }
                            newChatMenu
                        }
                    }
                }
            }
    }

    private var pageTitle: some View {
        Button {} label: {
            Text(fixedPage?.title ?? store.connection?.macName ?? "Chatterbox").font(.headline).lineLimit(1)
        }
        .buttonStyle(.plain)
        .accessibilityRemoveTraits(.isButton).accessibilityAddTraits(.isHeader)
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
        } else if page == .studios {
            studioWorkspace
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
        VStack(alignment: .leading, spacing: 0) {
            loadingStatus.padding(.horizontal, 16)
            if let problem = store.problem {
                MobileProblemCard(problem, updated: store.chatsUpdatedAt) { await store.loadChats() }
                    .padding(.horizontal, 16).padding(.vertical, 8)
            }
            if let list = store.chatList {
                MobileNewReplies(activity: list.activity ?? [], chats: allChats, summary: summary(for:), open: open,
                                 rename: beginRename, dedicated: true, query: search, cards: showsCards)
            } else { Spacer() }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(uiColor: .systemGroupedBackground))
        .accessibilityIdentifier("activity-page")
    }

    /// Top-level Agents list: dedicated category separate from Projects, Studios, and Chats.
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
            onOpenDesk: onOpenDesk,
            open: open,
            openByID: { sessionID in
                if let chat = allChats.first(where: { $0.id == sessionID }) {
                    open(chat)
                } else {
                    Task {
                        if let result = try? await store.detail(sessionID, since: nil), case .detail(let detail) = result {
                            open(detail.summary)
                        }
                    }
                }
            }
        )
        .environment(store)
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
        let moving = everyChat.filter { MobileSidequests.listedWithParent($0, in: everyChat) && $0.worktreeBranch == nil }
        guard !moving.isEmpty else { return groups }
        let movingIDs = Set(moving.map(\.id))
        return groups.map { group in
            var group = group
            var chats = group.chats.filter { !movingIDs.contains($0.id) }
            for parent in chats.map(\.id) {
                let quests = moving.filter { $0.sidequestOf == parent }.sorted { $0.updatedAt > $1.updatedAt }
                guard !quests.isEmpty, let at = chats.firstIndex(where: { $0.id == parent }) else { continue }
                chats.insert(contentsOf: quests, at: at + 1)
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

    /// Chats · All, on the Chats tab (the Desk took All's place in the tab bar).
    private var scopePicker: some View {
        Picker("Show", selection: Binding(get: { page }, set: { new in withAnimation(.easeOut(duration: 0.2)) { scope?.wrappedValue = new.rawValue } })) {
            ForEach(scopes) { Text($0.title).tag($0) }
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
                ContentUnavailableView(page == .all ? "No Sessions" : "No \(page.title)", systemImage: page.icon,
                                       description: Text(page == .all ? "Projects, Studios and sessions from the Mac show up here." : page == .studios ? "Studios you make on the Mac show up here." :
                                                         page == .projects ? "Projects you open on the Mac show up here." :
                                                         "Chats outside a project or Studio show up here."))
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

    private var chatCards: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 18) {
                if let listSearchField { listSearchField }
                loadingStatus
                if let problem = store.problem { MobileProblemCard(problem, updated: store.chatsUpdatedAt) { await store.loadChats() } }
                if let list = store.chatList {
                    if search.isEmpty, let pins = list.pins, !pins.isEmpty { MobilePinPills(pins: pins) }
                    emptyPage
                    ForEach(groups) { group in
                        VStack(alignment: .leading, spacing: 8) {
                            if showsHeader(group) { header(group).font(.footnote.weight(.semibold)).foregroundStyle(.secondary).textCase(.uppercase) }
                            // A session's sidequests, Sidechats and work threads are icons in its card,
                            // so it takes one column like any other (Shelby, 2026-11-21).
                            LazyVGrid(columns: cardColumns, alignment: .leading, spacing: 10) {
                                ForEach(Self.cardSegments(group.chats)) { segment in
                                    switch segment {
                                    case .grid(let chats):
                                        ForEach(chats) { chat in card(chat) }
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

    private func card(_ chat: Companion.ChatSummary, embedded: Bool = false) -> some View {
        ChatCard(chat: chat, showsThumbnail: page == .studios || (page == .all && studioChatIDs.contains(chat.id)), selected: sizeClass == .regular && selection == chat.id,
                 activity: sort == .active ? Self.activityLine(chat) : nil, embedded: embedded) { open(chat) }
            .contextMenu { chatActions(chat) }
    }

    /// A session with its worktrees, work threads, sidequests, and Sidechats: one card with
    /// the session on top and each child as a compact row inside it.
    private func familyCard(_ parent: Companion.ChatSummary, _ children: [Companion.ChatSummary]) -> some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        let selected = sizeClass == .regular && selection == parent.id
        // A child waiting or working counts for the family; waiting-on-you always wins over the spinner.
        var shown = parent
        if children.contains(where: \.isWaitingOnYou) { shown.isWaitingOnYou = true }
        if children.contains(where: \.isRunning) { shown.isRunning = true }
        return VStack(alignment: .leading, spacing: 0) {
            card(shown, embedded: true)
            if let subagents = shown.activeSubagents, !subagents.isEmpty {
                MobileSubagentPills(tasks: subagents, backend: shown.displayBackend, stale: store.isStale)
                    .padding(.horizontal, 9)
                    .padding(.bottom, 5)
            }
            MobileSidequestIcons(quests: children, fullWidth: true, open: open).padding(.horizontal, 9)
        }
        .padding(.bottom, 9)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(shape.fill(Color(uiColor: .secondarySystemGroupedBackground)))
        .overlay(shape.strokeBorder(selected ? Color.accentColor : Color.primary.opacity(0.06),
                                    lineWidth: selected ? 1.5 : 1))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("family-\(parent.id.uuidString)")
    }

    /// "Show N more" under a family's first children, "Show less" once it's open.
    private func familyToggle(_ parent: Companion.ChatSummary, hidden: Int) -> AnyView? {
        let expansion = MobileFamilyExpansion.shared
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
        guard var parent = chat.nestedParentID, parent != chat.id, byID[parent] != nil else { return nil }
        var seen: Set<UUID> = [chat.id, parent]
        while let next = byID[parent]?.nestedParentID, byID[next] != nil, seen.insert(next).inserted {
            parent = next
        }
        return parent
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
                                    Button { newChatStudio = studio; startingNewChat = true } label: {
                                        Image(systemName: "square.and.pencil").font(.title3).frame(width: 44, height: 44)
                                    }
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
                                            if !family.children.isEmpty { MobileSidequestIcons(quests: family.children, open: open).padding(.leading, 26) }
                                        }
                                        .padding(12)
                                        if family.id != studioFamilies.last?.id { Divider().padding(.leading, 38) }
                                    }
                                }
                                .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
                            } else {
                                LazyVGrid(columns: cardColumns, spacing: 10) {
                                    ForEach(studioFamilies) { family in
                                        studioFamilyCard(family)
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

    @ViewBuilder
    private func studioFamilyCard(_ family: Family) -> some View {
        let chat = family.parent
        let selected = sizeClass == .regular && selection == chat.id
        if family.children.isEmpty {
            ChatCard(chat: chat, showsThumbnail: true, selected: selected,
                     isNew: isNewReply(chat)) { open(chat) }
                .contextMenu { chatActions(chat) }
        } else {
            let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
            let shown = {
                var copy = chat
                if family.children.contains(where: \.isRunning) { copy.isRunning = true }
                if !copy.isRunning, family.children.contains(where: \.isWaitingOnYou) { copy.isWaitingOnYou = true }
                return copy
            }()
            VStack(alignment: .leading, spacing: 0) {
                ChatCard(chat: shown, showsThumbnail: true, selected: selected,
                         isNew: isNewReply(chat), embedded: true) { open(chat) }
                    .contextMenu { chatActions(chat) }
                MobileSidequestIcons(quests: family.children, fullWidth: true, open: open).padding(.horizontal, 9)
            }
            .padding(.bottom, 9)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(shape.fill(Color(uiColor: .secondarySystemGroupedBackground)))
            .clipShape(shape)
            .overlay(shape.strokeBorder(selected ? Color.accentColor : Color.primary.opacity(0.08),
                                        lineWidth: selected ? 1.5 : 1))
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("family-\(chat.id.uuidString)")
        }
    }

    private func isNewReply(_ chat: Companion.ChatSummary) -> Bool {
        (store.chatList?.activity ?? []).contains { $0.chatID == chat.id && MobileSeenReplies.shared.isNew($0) }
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

    private var chatList: some View {
        List {
            if let listSearchField {
                listSearchField.listRowBackground(Color.clear).listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
            }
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
                        let visible = MobileFamilyExpansion.shared.visible(family.children, of: family.parent.id)
                        let toggle = familyToggle(family.parent, hidden: visible.hidden)
                        let lastChild = visible.shown.last?.id
                        listRow(ChatRow(chat: family.parent, activity: sort == .active ? Self.activityLine(family.parent) : nil) { open(family.parent) }, family.parent,
                                top: true, bottom: lastChild == nil && toggle == nil)
                            .listRowInsets(sizeClass == .regular ? nil : compactInsets(leading: 0, top: true, bottom: lastChild == nil && toggle == nil))
                        ForEach(visible.shown) { child in
                            listRow(NestedChatRow(chat: child, parent: family.parent, compact: true) { open(child) }, child,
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

    private func registerRailMenu() {
        guard !railTab.isEmpty else { return }
        MobileRail.shared.setPageMenu(AnyView(pageMenuItems.environment(store)), in: railTab)
    }

    /// The page's ••• menu: in the bar over the list, and in the open Duo's rail (MobileRail).
    @ViewBuilder private var pageMenu: some View {
        Menu { pageMenuItems } label: { Image(systemName: "ellipsis") }
            .accessibilityLabel(page == .studios ? "Studio options" : "Connection")
    }

    /// The page's ⋯ items: its menu here, and the open Duo's rail menu (MobileRail).
    @ViewBuilder private var pageMenuItems: some View {
        connectionItems
        if page == .studios {
            // The open Studio's instructions (its header has New Session instead).
            if search.isEmpty, let group = visibleStudios.first, group.studioID != nil {
                Button { editingStudio = group } label: { Label("Studio Instructions\u{2026}", systemImage: "text.book.closed") }
            }
            Picker("Sort", selection: $sortName) {
                ForEach(Sort.allCases.filter { $0 != .tag }) { Text($0.title).tag($0.rawValue) }
            }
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
        if let connection = store.connection { Text("Connected to \(connection.macName)") }
        if enabled.contains(.agentBrowser) {
            Button { store.openAgentBrowser(for: selectedChat?.id) } label: { Label("Agent Browser", systemImage: "globe") }
                .accessibilityIdentifier("menu-browser")
        }
        if enabled.contains(.automations) {
            Button { showingAutomations = true } label: { Label("Automations", systemImage: "clock.arrow.circlepath") }
                .accessibilityIdentifier("menu-automations")
        }
        if enabled.contains(.archived) {
            Button { showingArchived = true } label: { Label("Archived", systemImage: "archivebox") }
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
    private func aboutColumnContent(_ chat: Companion.ChatSummary) -> some View {
        let shown = history?.id == chat.id ? history?.detail : nil
        return ScrollView {
            MobileAboutPanel(summary: shown?.summary ?? chat, detail: shown, chats: store.chatList?.groups.flatMap(\.chats) ?? [],
                             perform: { aboutColumn.send($0) }, sessionActions: true)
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
            // NavigationSplitView supplies the detail navigation container. A nested
            // stack can retain the old detail or reset compact-column navigation.
            ChatDetailView(chat: chat, open: open, history: history, closeChat: closeChat)
                .id(chat.id)
                .onAppear {
                    if isSelected && isAppActive { MobilePushNotifications.shared.readingChat = chat.id }
                }
                .onDisappear {
                    if MobilePushNotifications.shared.readingChat == chat.id { MobilePushNotifications.shared.readingChat = nil }
                }
        } else {
            ContentUnavailableView {
                Label("Choose a Session", systemImage: "bubble.left.and.bubble.right")
            } description: {
                Text("Your sessions from \(store.connection?.macName ?? "your Mac") are in the sidebar.")
            } actions: {
                // The list is a shelf here, and may be put away.
                if aboutColumn.listShelf, !aboutColumn.listShown {
                    Button("Show Sessions") { withAnimation(.snappy(duration: 0.25)) { aboutColumn.listShown = true } }
                        .accessibilityIdentifier("list-shelf-show")
                }
            }
        }
    }

    /// New chats: on their own, or in a Studio.
    /// Opens New Chat, where the agent, model, effort and permissions are picked first.
    /// On the Studios page it starts in the first Studio.
    @ViewBuilder
    private var newChatMenu: some View {
        if page == .agents {
            Button { addingAgent = true } label: {
                Image(systemName: "plus")
                    .foregroundStyle(.primary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("New Agent")
            .accessibilityIdentifier("agents-add")
        } else {
            Button {
                // From inside a Studio, the new session starts there; from the Studios index, in
                // the first one (it can be changed in the sheet).
                let open = newChatStudios.first { "studio-" + $0.id.uuidString == selectedStudioID }
                newChatStudio = page == .studios ? (open ?? newChatStudios.first)?.id : nil
                startingNewChat = true
            } label: {
                Image(systemName: "square.and.pencil")
            }
            .accessibilityLabel("New Chat")
        }
    }

    private var newChatStudios: [MobileNewChatSheet.Studio] {
        (store.chatList?.groups ?? []).filter { $0.kind == .studio }.compactMap { group in
            (group.studioID ?? UUID(uuidString: String(group.id.dropFirst("studio-".count)))).map { .init(id: $0, name: group.title) }
        }
    }

    private func archive(_ chat: Companion.ChatSummary) {
        Task {
            _ = try? await store.setArchived(true, chat: chat.id)
            if selection == chat.id { closeChat() }
            await store.loadChats()
        }
    }

    /// Nothing open beside the list (on iPhone, back to the list), on the same page.
    private func closeChat() {
        selection = nil
        opened = nil
        history?.cancel()
        history = nil
        compactColumn = .sidebar
    }

    private func beginRename(_ chat: Companion.ChatSummary) {
        newTitle = chat.title
        renaming = chat
    }

    private func rename(_ chat: Companion.ChatSummary, to title: String) {
        guard !title.isEmpty else { return }
        Task {
            do {
                let result = try await store.rename(chat.id, to: title)
                if selection == chat.id { opened = result.summary; history?.refresh(in: store, force: true) }
                await store.loadChats()
            } catch { managementError = error.localizedDescription }
        }
    }

    private func pin(_ chat: Companion.ChatSummary, _ pinned: Bool) {
        Task {
            do { try await store.setPinned(chat.id, pinned) } catch { managementError = error.localizedDescription }
        }
    }

    /// A row in list mode, with the open session's tint, its menu and Archive on a swipe.
    private func listRow(_ content: some View, _ chat: Companion.ChatSummary, top: Bool = true, bottom: Bool = true) -> some View {
        let regular = sizeClass == .regular
        return content
            .listRowBackground(regular ? (selection == chat.id ? AnyView(Color.primary.opacity(0.08)) : nil)
                               : AnyView(rowShape(top: top, bottom: bottom, selected: false)))
            .listRowSeparator(regular ? .automatic : .hidden)
            .contextMenu { chatActions(chat) }
            .swipeActions(edge: .trailing) {
                Button(role: .destructive) { archive(chat) } label: { Label("Archive", systemImage: "archivebox") }
            }
    }

    /// A row's part of its family's card on iPhone: rounded at the family's top and bottom
    /// only, 14 pt as the card view's cards.
    private func rowShape(top: Bool, bottom: Bool, selected: Bool) -> some View {
        UnevenRoundedRectangle(topLeadingRadius: top ? 14 : 0, bottomLeadingRadius: bottom ? 14 : 0,
                               bottomTrailingRadius: bottom ? 14 : 0, topTrailingRadius: top ? 14 : 0, style: .continuous)
            .fill(selected ? Color.primary.opacity(0.08) : Color(uiColor: .secondarySystemGroupedBackground))
            // 16 pt from the screen's edges, and 10 pt below a family's last row.
            .padding(.horizontal, 16)
            .padding(.bottom, bottom ? 10 : 0)
    }

    /// A row's insets inside its block on iPhone: the block's 16 pt margin plus 12 pt padding,
    /// and room for the 10 pt gap under a family's last row.
    private func compactInsets(leading: CGFloat, top: Bool, bottom: Bool) -> EdgeInsets {
        EdgeInsets(top: top ? 12 : 8, leading: 28 + leading, bottom: bottom ? 22 : 8, trailing: 28)
    }

    @ViewBuilder private func chatActions(_ chat: Companion.ChatSummary) -> some View {
        // Pins are the Mac's: worktrees, sidechats and work threads stay with their session there.
        if chat.worktreeBranch == nil, chat.sidechatOf == nil, chat.workOf == nil {
            Button { pin(chat, chat.pinnedRank == nil) } label: {
                Label(chat.pinnedRank == nil ? "Pin to Top" : "Unpin", systemImage: chat.pinnedRank == nil ? "pin" : "pin.slash")
            }
        }
        Button { beginRename(chat) } label: { Label("Rename", systemImage: "pencil") }
        if chat.canPromote == true {
            Button { promoting = .init(chat: chat, kind: .studio) } label: { Label("Move to Studio…", systemImage: "paintpalette") }
                .disabled(chat.isRunning)
            Button { promoting = .init(chat: chat, kind: .project) } label: { Label("Make Project…", systemImage: "folder.badge.plus") }
                .disabled(chat.isRunning)
        }
        Button(role: .destructive) { archive(chat) } label: { Label("Archive", systemImage: "archivebox") }
    }

    /// Opens a chat, even one the list doesn't show yet (a new, empty chat).
    /// The chat with this id in the current list (any page).
    private func summary(for id: UUID) -> Companion.ChatSummary? {
        store.chatList?.groups.lazy.flatMap(\.chats).first { $0.id == id }
    }

    private func open(_ chat: Companion.ChatSummary) {
        if aboutColumn.listShown { withAnimation(.snappy(duration: 0.25)) { aboutColumn.listShown = false } }
        opened = chat
        selection = chat.id
        if history?.id != chat.id {
            history?.cancel()
            history = MobileChatHistory(id: chat.id)
        }
        history?.refresh(in: store, force: true)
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
        return allChats.first { $0.id == selection } ?? (opened?.id == selection ? opened : nil)
    }
}

struct ChatRow: View {
    @Environment(MobileStore.self) private var store
    @State private var projectIcon: UIImage?
    @State private var projectIconShown: String?
    let chat: Companion.ChatSummary
    var activity: String? = nil
    var status: String? = nil
    var isNew = false
    var open: () -> Void

    private var resolvedProjectIcon: UIImage? {
        if let projectIcon { return projectIcon }
        guard let rev = chat.projectIcon else { return nil }
        return MobileImageCache.shared.memoryImage(MobileStore.projectIconCacheKey(chat: chat.id, key: rev))
    }
    private var resolvedAgent: Companion.DeskAgent? {
        guard chat.worktreeBranch == nil, let agents = store.latestDesk?.agents else { return nil }
        if let aid = chat.agentID, let match = agents.first(where: { $0.id == aid }) { return match }
        return agents.first(where: { $0.sessionID == chat.id })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Button(action: open) {
                HStack(alignment: .center, spacing: 10) {
                    if let agent = resolvedAgent {
                        HStack(spacing: 6) {
                            MobileAgentAvatar(agent: agent, size: 24)
                            Group {
                                if chat.bedrockModel != nil {
                                    Image(systemName: "cloud.fill")
                                        .resizable().scaledToFit().frame(width: 13, height: 13)
                                        .foregroundStyle(MobileConversationStyle.accent(for: "bedrock"))
                                } else {
                                    Image((Backend(rawValue: chat.backend) ?? .claude).iconName)
                                        .resizable().scaledToFit().frame(width: 13, height: 13)
                                        .foregroundStyle(MobileConversationStyle.accent(for: chat.backend))
                                }
                            }
                            .accessibilityLabel(chat.bedrockModel != nil ? "Bedrock" : Backend.label(chat.backend))
                        }
                    } else if let icon = resolvedProjectIcon, chat.worktreeBranch == nil {
                        HStack(spacing: 6) {
                            Image(uiImage: icon).resizable().scaledToFit()
                                .frame(width: 24, height: 24)
                                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))
                            Group {
                                if chat.bedrockModel != nil {
                                    Image(systemName: "cloud.fill")
                                        .resizable().scaledToFit().frame(width: 13, height: 13)
                                        .foregroundStyle(MobileConversationStyle.accent(for: "bedrock"))
                                } else {
                                    Image((Backend(rawValue: chat.backend) ?? .claude).iconName)
                                        .resizable().scaledToFit().frame(width: 13, height: 13)
                                        .foregroundStyle(MobileConversationStyle.accent(for: chat.backend))
                                }
                            }
                            .accessibilityLabel(chat.bedrockModel != nil ? "Bedrock" : Backend.label(chat.backend))
                        }
                    } else {
                        Group {
                            if chat.worktreeBranch != nil {
                                Image(systemName: "arrow.triangle.branch").frame(width: 16, height: 16)
                            } else if chat.bedrockModel != nil {
                                Image(systemName: "cloud.fill")
                                    .resizable().scaledToFit().frame(width: 16, height: 16)
                                    .foregroundStyle(MobileConversationStyle.accent(for: "bedrock"))
                            } else {
                                Image((Backend(rawValue: chat.backend) ?? .claude).iconName)
                                    .resizable().scaledToFit().frame(width: 16, height: 16)
                                    .foregroundStyle(MobileConversationStyle.accent(for: chat.backend))
                            }
                        }
                        .foregroundStyle(.secondary)
                        .accessibilityLabel(chat.bedrockModel != nil ? "Bedrock" : Backend.label(chat.backend))
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text(chat.worktreeBranch ?? chat.project ?? chat.title).lineLimit(1)
                        if let subtitle = chat.subtitle ?? (chat.project != nil ? chat.title : nil) {
                            Text(subtitle)
                                .font(.caption)
                                .foregroundStyle(chat.isWaitingOnYou ? Color.attention : Color.secondary)
                                .lineLimit(2)
                        }
                        if let status { Text(status).font(.caption).foregroundStyle(.secondary) }
                        if let activity { ActivityLine(text: activity) }
                    }
                    Spacer(minLength: 0)
                    if let queued = chat.queuedCount, queued > 0 {
                        MobileQueuedBadge(count: queued, isRunning: chat.isRunning)
                    }
                    if chat.isWaitingOnYou {
                        Image(systemName: "exclamationmark.circle.fill")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(Color.attention)
                    } else if chat.isRunning {
                        MobileWorkingMark()
                    } else if isNew {
                        Circle().fill(.blue).frame(width: 8, height: 8)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("chat-\(chat.id.uuidString)")
            .accessibilityHint(chat.worktreeBranch != nil ? "Worktree of the project above" : "")
            // Pins keep their own actions instead of being nested inside the chat button.
            if let pins = chat.pins, !pins.isEmpty {
                MobilePinPills(pins: pins).padding(.leading, 24)
            }
        }
        .padding(.vertical, 2)
        // A worktree sits indented under its project.
        .padding(.leading, chat.worktreeBranch != nil ? 22 : 0)
        .task(id: "\(chat.id.uuidString)|\(chat.projectIcon ?? "")|\(store.connection?.hosts.first ?? "")") {
            guard let rev = chat.projectIcon, chat.worktreeBranch == nil else { projectIcon = nil; projectIconShown = nil; return }
            if projectIcon != nil, projectIconShown == rev { return }
            if let loaded = try? await store.projectIcon(rev, in: chat.id) {
                projectIcon = loaded
                projectIconShown = rev
            }
        }
    }
}

/// Which families show all their children (ThreadFamilyLimit), for as long as the app runs.
@MainActor @Observable final class MobileFamilyExpansion {
    static let shared = MobileFamilyExpansion()
    var ids: Set<UUID> = []
    func toggle(_ id: UUID) { if ids.contains(id) { ids.remove(id) } else { ids.insert(id) } }
    func visible(_ children: [Companion.ChatSummary], of parent: UUID) -> (shown: [Companion.ChatSummary], hidden: Int) {
        ThreadFamilyLimit.visible(children, expanded: ids.contains(parent), updatedAt: \.updatedAt) { $0.isWaitingOnYou || $0.isRunning }
    }
}

/// A worktree, work thread, sidequest, or Sidechat as a row inside its session's card: its name, latest line and state.
struct NestedChatRow: View {
    let chat: Companion.ChatSummary
    let parent: Companion.ChatSummary
    var selected = false
    /// Activity: an unread reply (a blue dot), and its state ("New reply · 13 min. ago").
    var isNew = false
    var status: String? = nil
    /// In a list row, which brings its own insets.
    var compact = false
    var open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: chat.nestedKindIcon)
                    .font(.caption).foregroundStyle(.secondary).frame(width: 16)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(chat.worktreeBranch ?? chat.title).font(.subheadline.weight(.medium)).lineLimit(1)
                    if let subtitle = chat.subtitle {
                        Text(subtitle).font(.caption)
                            .foregroundStyle(chat.isWaitingOnYou ? Color.attention : Color.secondary).lineLimit(1)
                    }
                    if let status { Text(status).font(.caption2).foregroundStyle(.tertiary).lineLimit(1) }
                }
                Spacer(minLength: 0)
                if chat.isWaitingOnYou {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Color.attention)
                        .accessibilityLabel("Waiting on you")
                } else if chat.isRunning {
                    MobileWorkingMark(size: .mini)
                } else if isNew {
                    Circle().fill(.blue).frame(width: 8, height: 8).accessibilityLabel("New reply")
                }
            }
            .padding(.horizontal, compact ? 0 : 12).padding(.vertical, compact ? 4 : 8)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .background(selected ? Color.primary.opacity(0.08) : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("chat-\(chat.id.uuidString)")
        .accessibilityHint("\(chat.nestedShortKind) of \(parent.project ?? parent.title)")
    }
}

/// A chat as a card: its agent, name, latest line and state, sized to sit two to a row.
struct ChatCard: View {
    @Environment(MobileStore.self) private var store
    @State private var thumbnail: UIImage?
    @State private var thumbnailShown: String?
    @State private var projectIcon: UIImage?
    @State private var projectIconShown: String?
    private var thumbnailKey: String { "\(showsThumbnail)|\(chat.thumbnail?.id.uuidString ?? "")|\(chat.thumbnail?.revision ?? "")" }
    private var resolvedProjectIcon: UIImage? {
        if let projectIcon { return projectIcon }
        guard let rev = chat.projectIcon, chat.worktreeBranch == nil else { return nil }
        return MobileImageCache.shared.memoryImage(MobileStore.projectIconCacheKey(chat: chat.id, key: rev))
    }
    private var resolvedAgent: Companion.DeskAgent? {
        guard chat.worktreeBranch == nil, let agents = store.latestDesk?.agents else { return nil }
        if let aid = chat.agentID, let match = agents.first(where: { $0.id == aid }) { return match }
        return agents.first(where: { $0.sessionID == chat.id })
    }
    let chat: Companion.ChatSummary
    var showsThumbnail = false
    var selected = false
    var isNew = false
    var activity: String? = nil
    var status: String? = nil
    /// Inside a family card (ChatListView.familyCard), which draws the card around it.
    var embedded = false
    /// Its accessibility name, when not "chat-<id>" (a Desk card's session: its Open's name).
    var identifier: String? = nil
    var open: () -> Void

    private static func shortAge(since date: Date, now: Date = Date()) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(date)))
        if seconds < 60 { return "now" }
        let minutes = seconds / 60
        if minutes < 60 { return "\(minutes)m" }
        let hours = minutes / 60
        if hours < 24 { return "\(hours)h" }
        let days = hours / 24
        if days < 28 { return "\(days)d" }
        let weeks = days / 7
        if weeks < 8 { return "\(weeks)w" }
        return "\(max(1, days / 30))mo"
    }

    @ViewBuilder
    private func agentGlyph(size: CGFloat) -> some View {
        if chat.worktreeBranch != nil {
            Image(systemName: "arrow.triangle.branch")
                .font(.system(size: size, weight: .medium))
                .foregroundStyle(.secondary)
        } else if chat.bedrockModel != nil {
            Image(systemName: "cloud.fill")
                .resizable().scaledToFit().frame(width: size, height: size)
                .foregroundStyle(MobileConversationStyle.accent(for: "bedrock"))
        } else {
            Image((Backend(rawValue: chat.backend) ?? .claude).iconName)
                .resizable().scaledToFit().frame(width: size, height: size)
                .foregroundStyle(MobileConversationStyle.accent(for: chat.backend))
        }
    }

    var body: some View {
        Button(action: open) {
            if showsThumbnail { studioCard } else {
            let hasBottomMeta = activity != nil || status != nil
            let cardHeight: CGFloat = activity != nil ? 90 : 72
            VStack(alignment: .leading, spacing: hasBottomMeta ? 5 : 8) {
                HStack(alignment: .center, spacing: 6) {
                    if let agent = resolvedAgent {
                        HStack(spacing: 6) {
                            MobileAgentAvatar(agent: agent, size: 22)
                            agentGlyph(size: 14)
                        }
                    } else if let icon = resolvedProjectIcon {
                        HStack(spacing: 6) {
                            Image(uiImage: icon).resizable().scaledToFit()
                                .frame(width: 22, height: 22)
                                .clipShape(RoundedRectangle(cornerRadius: 5.5, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 5.5, style: .continuous).strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))
                            agentGlyph(size: 14)
                        }
                    } else {
                        agentGlyph(size: 20)
                            .frame(height: 22, alignment: .center)
                    }
                    Spacer(minLength: 0)
                    if let queued = chat.queuedCount, queued > 0 {
                        MobileQueuedBadge(count: queued, isRunning: chat.isRunning)
                    }
                    if chat.isWaitingOnYou {
                        Image(systemName: "exclamationmark.circle.fill")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(Color.attention)
                            .accessibilityLabel("Waiting on you")
                    } else if chat.isRunning {
                        MobileWorkingMark(size: .mini).accessibilityLabel("Working")
                    } else if isNew {
                        Circle().fill(.blue).frame(width: 8, height: 8).accessibilityLabel("New reply")
                    } else {
                        Text(Self.shortAge(since: chat.updatedAt))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                Text(chat.worktreeBranch ?? chat.project ?? chat.title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if !embedded, let subagents = chat.activeSubagents, !subagents.isEmpty {
                    MobileSubagentPills(tasks: subagents, backend: chat.displayBackend, stale: store.isStale)
                }
                if hasBottomMeta {
                    Spacer(minLength: 0)
                    if let activity {
                        ActivityLine(text: activity)
                    } else if let status {
                        Text(status)
                            .font(.caption2)
                            .foregroundStyle(chat.isWaitingOnYou ? Color.attention : .secondary)
                            .lineLimit(1)
                    }
                }
            }
            .padding(.horizontal, 11)
            .padding(.top, 11)
            .padding(.bottom, embedded ? 8 : 12)
            .frame(maxWidth: .infinity, minHeight: embedded ? nil : cardHeight, maxHeight: embedded ? nil : .infinity, alignment: .topLeading)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(embedded ? Color.clear : Color(uiColor: .secondarySystemGroupedBackground)))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(embedded ? Color.clear : selected ? Color.accentColor : Color.primary.opacity(0.06),
                              lineWidth: selected ? 1.5 : 1))
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(identifier ?? "chat-\(chat.id.uuidString)")
        // Restarts on another address too, as a chat's images do (RemoteImage); a picture
        // already showing stays.
        .task(id: "\(thumbnailKey)|\(store.connection?.hosts.first ?? "")") {
            let key = thumbnailKey
            if thumbnail != nil, thumbnailShown == key { return }
            thumbnail = nil
            if showsThumbnail, let file = chat.thumbnail {
                thumbnail = try? await store.thumbnail(file, in: chat.id)
                thumbnailShown = thumbnail == nil ? nil : key
            }
        }
        .task(id: "\(chat.id.uuidString)|\(chat.projectIcon ?? "")|\(store.connection?.hosts.first ?? "")") {
            guard let rev = chat.projectIcon, chat.worktreeBranch == nil else { projectIcon = nil; projectIconShown = nil; return }
            if projectIcon != nil, projectIconShown == rev { return }
            if let loaded = try? await store.projectIcon(rev, in: chat.id) {
                projectIcon = loaded
                projectIconShown = rev
            }
        }
    }

    private var studioCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            Group {
                if let thumbnail {
                    Image(uiImage: thumbnail).resizable().scaledToFit()
                        .accessibilityLabel("Latest image in " + chat.title)
                } else if let agent = resolvedAgent {
                    MobileAgentAvatar(agent: agent, size: 42)
                        .accessibilityHidden(true)
                } else if let icon = resolvedProjectIcon {
                    Image(uiImage: icon).resizable().scaledToFit()
                        .frame(width: 36, height: 36)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .opacity(0.85)
                        .accessibilityHidden(true)
                } else {
                    agentGlyph(size: 32)
                        .opacity(0.35)
                        .accessibilityHidden(true)
                }
            }
            .frame(maxWidth: .infinity).frame(height: 112)
            .background(Color.primary.opacity(0.04))
            .clipped()
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .center, spacing: 5) {
                    if let agent = resolvedAgent {
                        MobileAgentAvatar(agent: agent, size: 16)
                        agentGlyph(size: 11)
                    } else if let icon = resolvedProjectIcon {
                        Image(uiImage: icon).resizable().scaledToFit()
                            .frame(width: 16, height: 16)
                            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 4, style: .continuous).strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))
                        agentGlyph(size: 11)
                    } else {
                        agentGlyph(size: 14)
                    }
                    Spacer(minLength: 0)
                    if let queued = chat.queuedCount, queued > 0 {
                        MobileQueuedBadge(count: queued, isRunning: chat.isRunning)
                    }
                    if chat.isWaitingOnYou {
                        Image(systemName: "exclamationmark.circle.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Color.attention)
                    } else if chat.isRunning {
                        MobileWorkingMark(size: .mini, tint: MobileConversationStyle.accent(for: chat.displayBackend))
                    } else if isNew {
                        Circle().fill(.blue).frame(width: 7, height: 7)
                    } else {
                        Text(Self.shortAge(since: chat.updatedAt))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(height: 16)
                Text(chat.project ?? chat.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if !embedded, let subagents = chat.activeSubagents, !subagents.isEmpty {
                    MobileSubagentPills(tasks: subagents, backend: chat.displayBackend, stale: store.isStale)
                }
            }.padding(9)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(embedded ? Color.clear : Color(uiColor: .secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: embedded ? 0 : 16))
        .overlay(RoundedRectangle(cornerRadius: embedded ? 0 : 16).strokeBorder(embedded ? Color.clear : selected ? Color.accentColor : Color.primary.opacity(0.08)))
        .contentShape(RoundedRectangle(cornerRadius: embedded ? 0 : 16))
    }

}

/// A Studio on the Studios page: its newest picture, its name, how many sessions it has, and
/// how many need you or are working. Tap to see its sessions.
private struct StudioIndexCard: View {
    let group: Companion.ChatGroup
    let open: () -> Void
    @Environment(MobileStore.self) private var store
    @State private var cover: UIImage?
    private var coverChat: Companion.ChatSummary? { group.chats.first { $0.thumbnail != nil } }

    var body: some View {
        let waiting = group.chats.filter(\.isWaitingOnYou).count
        let working = group.chats.filter(\.isRunning).count
        Button(action: open) {
            VStack(alignment: .leading, spacing: 0) {
                Color(uiColor: .tertiarySystemFill)
                    .aspectRatio(4 / 3, contentMode: .fit)
                    .overlay {
                        if let cover { Image(uiImage: cover).resizable().scaledToFill() }
                        else { Image(systemName: "paintpalette").font(.title).foregroundStyle(.secondary) }
                    }
                    .clipped()
                VStack(alignment: .leading, spacing: 4) {
                    let sessionCount = group.chats.count { !MobileSidequests.listedWithParent($0, in: group.chats) }
                    let waitingText = "\(waiting) need\(waiting == 1 ? "s" : "") you"
                    Text(group.title).font(.headline).lineLimit(1)
                    Text("\(sessionCount) session\(sessionCount == 1 ? "" : "s")").font(.caption).foregroundStyle(.secondary)
                    if waiting > 0 || working > 0 {
                        HStack(spacing: 8) {
                            if waiting > 0 { Label(waitingText, systemImage: "exclamationmark.circle.fill").foregroundStyle(.orange) }
                            if working > 0 { Label("\(working) working", systemImage: "circle.dotted").foregroundStyle(.secondary) }
                        }
                        .font(.caption2.weight(.medium)).labelStyle(.titleAndIcon).lineLimit(1)
                    }
                }
                .padding(10)
                // Room for the status line on every card, so a row of cards lines up.
                .frame(maxWidth: .infinity, minHeight: 82, maxHeight: 82, alignment: .topLeading)
            }
            .background(Color(uiColor: .secondarySystemGroupedBackground))
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(waiting > 0 ? Color.orange : Color.primary.opacity(0.08), lineWidth: waiting > 0 ? 2 : 1))
            .contentShape(RoundedRectangle(cornerRadius: 14))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("studio-select-" + group.id)
        .accessibilityLabel("\(group.title), \(group.chats.count) sessions\(waiting > 0 ? ", \(waiting) need you" : "")")
        .task(id: coverChat.map { "\($0.id)|\($0.thumbnail?.id.uuidString ?? "")|\($0.thumbnail?.revision ?? "")" } ?? "") {
            guard let chat = coverChat, let file = chat.thumbnail else { cover = nil; return }
            cover = try? await store.thumbnail(file, in: chat.id)
        }
    }
}

/// A session working, as of the Mac's last answer: a spinner; while the Mac can't be reached,
/// a still grey clock ("last seen working"), so nothing spins on old news.
struct MobileWorkingMark: View {
    @Environment(MobileStore.self) private var store
    var size: ControlSize = .small
    var tint: Color? = nil

    var body: some View {
        if store.isStale {
            Image(systemName: "clock").font(size == .mini ? .caption2 : .footnote).foregroundStyle(Color.metadata)
                .accessibilityLabel("Last seen working")
        } else {
            ProgressView().controlSize(size).tint(tint)
        }
    }
}

/// Trouble reaching the Mac, as a small card: its first sentence as the title, the rest under it,
/// when what's shown was last updated, and Retry.
struct MobileProblemCard: View {
    private let title: String
    private let detail: String
    private let updated: Date?
    private let retry: (() async -> Void)?
    @State private var retrying = false

    /// `updated`: when what's still shown came from the Mac. `retry`: tries again now.
    init(_ problem: String, updated: Date? = nil, retry: (() async -> Void)? = nil) {
        let parts = problem.split(separator: ". ", maxSplits: 1)
        title = String(parts[0]).trimmingCharacters(in: CharacterSet(charactersIn: "."))
        detail = parts.count > 1 ? String(parts[1]) : ""
        self.updated = updated
        self.retry = retry
    }

    /// "Last updated 9:12", or with its day when it isn't today.
    static func lastUpdated(_ date: Date) -> String {
        "Last updated " + (Calendar.current.isDateInToday(date) ? date.formatted(date: .omitted, time: .shortened)
                                                                 : date.formatted(.dateTime.month(.abbreviated).day().hour().minute()))
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: title.hasPrefix("Can't reach") ? "wifi.exclamationmark" : "exclamationmark.triangle").foregroundStyle(.orange).font(.body.weight(.semibold))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.weight(.semibold))
                if !detail.isEmpty { Text(detail).font(.footnote).foregroundStyle(Color.metadata).fixedSize(horizontal: false, vertical: true) }
                if let updated {
                    Text(Self.lastUpdated(updated)).font(.footnote.weight(.medium)).foregroundStyle(Color.metadata)
                        .padding(.top, 2)
                        .accessibilityIdentifier("problem-updated")
                }
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 0)
            if let retry {
                Button {
                    guard !retrying else { return }
                    retrying = true
                    Task { await retry(); retrying = false }
                } label: {
                    if retrying { ProgressView().controlSize(.small).frame(minWidth: 44) } else { Text("Retry").fontWeight(.semibold) }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(retrying)
                .accessibilityLabel(retrying ? "Retrying" : "Retry")
                .accessibilityIdentifier("problem-retry")
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .accessibilityElement(children: .contain)
    }
}

/// The active fold in session-list coordinates. Observe layout and posture changes even
/// when the window's overall size stays unchanged (flat → partially folded).
private struct SessionDivisionProbe: UIViewRepresentable {
    @Binding var division: CGRect?

    func makeUIView(context: Context) -> Probe {
        let probe = Probe()
        probe.report = { frame in if division != frame { division = frame } }
        return probe
    }

    func updateUIView(_ probe: Probe, context: Context) {
        probe.report = { frame in if division != frame { division = frame } }
    }

    final class Probe: UIView {
        var report: (CGRect?) -> Void = { _ in }
        private var timer: Timer?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            timer?.invalidate()
            guard window != nil else { return }
            timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.check() }
            }
        }

        override func layoutSubviews() { super.layoutSubviews(); check() }

        private func check() {
            var frame: CGRect?
            var margins = UIEdgeInsets.zero
            if #available(iOS 27.1, *), let region = reservedRegions(kind: .division).first(where: \.isActive) {
                frame = region.frame
                margins = region.margins
            }
            #if DEBUG
            // Native iPad fixture: simulate the region the real Duo reports while bent.
            // Fractions are deliberately asymmetric in the regression to catch a fixed
            // half-width layout or the old 460-point sidebar cap.
            if let raw = ProcessInfo.processInfo.environment["CHATTERBOX_TEST_SESSION_DIVISION"],
               let fraction = Double(raw), fraction > 0, fraction < 1 {
                let margin = Double(ProcessInfo.processInfo.environment["CHATTERBOX_TEST_SESSION_DIVISION_MARGIN"] ?? "") ?? 0
                frame = CGRect(x: bounds.width * fraction - 6 - margin, y: 0, width: 12 + 2 * margin, height: bounds.height)
                margins = UIEdgeInsets(top: 0, left: margin, bottom: 0, right: margin)
            }
            #endif
            // UIKit includes touch-clearance margins in the region. They are not an
            // empty strip between screens; divide at the physical hinge instead.
            let value = frame.map { $0.inset(by: margins) }
            // Defer the binding write until UIKit has finished its layout callback.
            DispatchQueue.main.async { [weak self] in self?.report(value) }
        }
    }
}

/// Clips horizontally to a pane's width while leaving top and bottom open so navigation bars,
/// scroll views, and the composer's `.bar` background bleed cleanly into the top and bottom safe areas.
private struct HorizontalClipShape: Shape {
    func path(in rect: CGRect) -> Path {
        Path(CGRect(x: rect.minX, y: -1000, width: rect.width, height: rect.height + 2000))
    }
}

/// UIKit hands the sidebar's navigation stack the window's whole right inset (the tab bar
/// column on a landscape iPhone Duo, 84 points) though the sidebar is nowhere near that edge,
/// leaving its search field and list short of its divider. This trims the sidebar hosting
/// controller's insets to the part of the window's insets it actually overlaps.
private struct SafeAreaToOwnFrame: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> Trimmer { Trimmer() }
    func updateUIViewController(_ controller: Trimmer, context: Context) { controller.trim() }

    final class Trimmer: UIViewController {
        override func viewDidLayoutSubviews() { super.viewDidLayoutSubviews(); trim() }
        override func viewSafeAreaInsetsDidChange() { super.viewSafeAreaInsetsDidChange(); DispatchQueue.main.async { [weak self] in self?.trim() } }

        func trim() {
            // The sidebar's own hosting controller, inside the navigation controller.
            guard let host = parent, let window = host.view.window else { return }
            let frame = host.view.convert(host.view.bounds, to: window)
            let edges = window.safeAreaInsets
            // What the window's insets cover of this frame, on each side.
            let left = max(0, edges.left - frame.minX), right = max(0, edges.right - (window.bounds.width - frame.maxX))
            let added = host.additionalSafeAreaInsets
            let inherited = (left: host.view.safeAreaInsets.left - added.left, right: host.view.safeAreaInsets.right - added.right)
            let wanted = UIEdgeInsets(top: added.top, left: left - inherited.left, bottom: added.bottom, right: right - inherited.right)
            if abs(wanted.left - added.left) > 0.5 || abs(wanted.right - added.right) > 0.5 { host.additionalSafeAreaInsets = wanted }
        }
    }
}

/// Settings, from the ⋯ menu: Notifications, Appearance and Unpair in one place (Shelby,
/// 2026-11-09; Mac Screen, Activity History, Usage and Saved PDFs left the menu).
struct MobileSettingsSheet: View {
    @Environment(MobileStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var confirmingUnpair = false
    @AppStorage(SendDelayPreference.enabledKey) private var sendDelayEnabled = false
    @AppStorage(SendDelayPreference.secondsKey) private var sendDelaySeconds = SendDelayPreference.defaultSeconds
    @AppStorage(SendDelayPreference.styleKey) private var sendDelayStyleRaw = SendDelayPreference.defaultStyle.rawValue
    @AppStorage(MobileMenuPreferences.itemsKey, store: AppPreferences.defaults) private var menuItemsRaw = MobileMenuPreferences.defaultRaw

    var body: some View {
        NavigationStack {
            List {
                if let connection = store.connection {
                    Section { LabeledContent("Connected to", value: connection.macName) }
                }
                Section {
                    NavigationLink { MobileNotificationSettings().environment(store) } label: { Label("Notifications", systemImage: "bell") }
                    NavigationLink { MobileAppearanceSettings(embedded: true) } label: { Label("Appearance", systemImage: "paintbrush") }
                    NavigationLink { MobileSecretsView().environment(store) } label: { Label("Secrets", systemImage: "key") }
                        .accessibilityIdentifier("settings-secrets")
                }
                Section {
                    NavigationLink { MobileMenuCustomizationView() } label: {
                        LabeledContent {
                            Text("\(MobileMenuPreferences.enabledSet(from: menuItemsRaw).count + 1) items")
                                .foregroundStyle(.secondary)
                        } label: {
                            Label("⋯ Menu Items", systemImage: "ellipsis.circle")
                        }
                    }
                    .accessibilityIdentifier("settings-menu-items")
                } header: {
                    Text("Menu")
                } footer: {
                    // Shake to Screenshot is gone (Shelby, 2026-12-08: it didn't work for her); Feedback in the menu does it.
                    Text("Choose which items appear in the ⋯ menu.")
                }
                Section {
                    Toggle("Delay sending prompts", isOn: $sendDelayEnabled)
                    if sendDelayEnabled {
                        let chosenStyle = SendDelayPreference.style(for: sendDelayStyleRaw)
                        Stepper("Wait \(sendDelaySeconds)s before sending", value: $sendDelaySeconds, in: SendDelayPreference.range)
                        Picker("Countdown style", selection: $sendDelayStyleRaw) {
                            ForEach(SendDelayStyle.allCases) { style in
                                Text(style.label).tag(style.rawValue)
                            }
                        }
                        VStack(alignment: .leading, spacing: 6) {
                            Text(chosenStyle.summary)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            SendDelayStylePreview(
                                style: chosenStyle,
                                durationSeconds: sendDelaySeconds,
                                bubbleColor: MobileConversationStyle.bubble(for: "claude"),
                                fillOpacity: 1.0,
                                cornerRadius: 20,
                                solidBubble: true
                            )
                        }
                        .padding(.vertical, 2)
                    }
                } header: {
                    Text("Sending")
                } footer: {
                    Text("Holds each sent prompt in the session for a few seconds so you can type a follow-up to combine with it, tap to recall and edit, or send immediately.")
                }
                Section {
                    NavigationLink {
                        ChangelogList().navigationTitle("What's New").navigationBarTitleDisplayMode(.inline)
                    } label: { Label("What's New", systemImage: "sparkles") }
                        .accessibilityIdentifier("settings-whats-new")
                }
                Section {
                    Button("Unpair This \(UIDevice.current.model)", role: .destructive) { confirmingUnpair = true }
                        .accessibilityIdentifier("settings-unpair")
                } footer: {
                    Text("Unpairing forgets this Mac on this \(UIDevice.current.model). Pair again with a new code from the Mac.")
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .confirmationDialog("Unpair this \(UIDevice.current.model)?", isPresented: $confirmingUnpair, titleVisibility: .visible) {
                Button("Unpair", role: .destructive) { dismiss(); store.forget() }
                Button("Cancel", role: .cancel) {}
            }
        }
    }
}

/// Lets you choose which shortcuts appear in the mobile ⋯ menu.
private struct MobileMenuCustomizationView: View {
    @AppStorage(MobileMenuPreferences.itemsKey, store: AppPreferences.defaults) private var menuItemsRaw = MobileMenuPreferences.defaultRaw

    private var enabled: Set<MobileMenuOption> {
        MobileMenuPreferences.enabledSet(from: menuItemsRaw)
    }

    private func binding(for option: MobileMenuOption) -> Binding<Bool> {
        Binding(
            get: { enabled.contains(option) },
            set: { on in
                var next = enabled
                if on { next.insert(option) } else { next.remove(option) }
                menuItemsRaw = MobileMenuPreferences.encode(next)
            }
        )
    }

    var body: some View {
        List {
            Section {
                ForEach(MobileMenuOption.allCases) { option in
                    Toggle(isOn: binding(for: option)) {
                        Label(option.title, systemImage: option.systemImage)
                    }
                    .accessibilityIdentifier("menu-option-\(option.rawValue)")
                }
                HStack {
                    Label("Settings", systemImage: "gearshape")
                    Spacer()
                    Text("Always shown")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .foregroundStyle(.secondary)
            } footer: {
                Text("Controls what appears in the ⋯ menu on session lists and the open Duo rail. Settings always stays available.")
            }
            if menuItemsRaw != MobileMenuPreferences.defaultRaw {
                Section {
                    Button("Reset to Defaults") {
                        menuItemsRaw = MobileMenuPreferences.defaultRaw
                    }
                    .accessibilityIdentifier("menu-options-reset")
                }
            }
        }
        .navigationTitle("⋯ Menu Items")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Flame and turn count beside it (a Label in a sidebar list puts the icon in
/// a wide column of its own).
struct ActivityLine: View {
    let text: String
    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: "flame")
            Text(text).monospacedDigit()
        }
        .font(.caption2)
        .foregroundStyle(.orange)
        .accessibilityElement(children: .combine)
    }
}

/// Compact top-right queued prompt pill on cards and rows, styled with the Queued Messages
/// color chosen in Appearance (stronger fill and outline once the turn finishes and prompts are ready).
struct MobileQueuedBadge: View {
    let count: Int
    let isRunning: Bool
    @AppStorage(MobileAppearance.queuedKey, store: AppPreferences.defaults) private var queuedColorID = ReaderStyle.queuedDefault
    private var tint: Color { ReaderStyle.bubbleColor(queuedColorID) }
    var body: some View {
        HStack(spacing: 2.5) {
            Image(systemName: "clock")
                .font(.system(size: 9, weight: .bold))
            Text("\(count)")
                .font(.system(size: 10.5, weight: .bold).monospacedDigit())
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(tint.opacity(isRunning ? 0.16 : 0.26), in: Capsule())
        .overlay(Capsule().strokeBorder(tint.opacity(isRunning ? 0 : 0.55), lineWidth: 1))
        .fixedSize()
        .accessibilityLabel("\(count) queued prompt\(count == 1 ? "" : "s")\(isRunning ? "" : ", ready to send")")
        .accessibilityIdentifier("card-queued-badge")
    }
}

/// Archived sessions, newest first, searchable: tap one to open it (its menu has Unarchive),
/// or swipe to unarchive it here.
struct MobileArchivedSheet: View {
    let pick: (Companion.ChatSummary) -> Void
    @Environment(MobileStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    @State private var chats: [Companion.ChatSummary]?
    @State private var problem: String?

    var body: some View {
        NavigationStack {
            List {
                if let problem {
                    Text(problem).font(.callout).foregroundStyle(.secondary)
                } else if let chats, chats.isEmpty {
                    Text(search.isEmpty ? "No archived sessions." : "No archived sessions match.").foregroundStyle(.secondary)
                }
                ForEach(chats ?? []) { chat in
                    ChatRow(chat: chat) { pick(chat); dismiss() }
                        .swipeActions(edge: .trailing) {
                            Button { unarchive(chat) } label: { Label("Unarchive", systemImage: "tray.and.arrow.up") }.tint(.blue)
                        }
                }
            }
            .overlay { if chats == nil, problem == nil { ProgressView() } }
            .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search archived")
            .navigationTitle("Archived")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .task(id: search) {
                if !search.isEmpty { try? await Task.sleep(for: .milliseconds(300)) }
                guard !Task.isCancelled else { return }
                do { chats = try await store.archivedChats(matching: search); problem = nil }
                catch { if !Task.isCancelled { problem = "Couldn't load archived sessions: \(error.localizedDescription)" } }
            }
        }
        .accessibilityIdentifier("archived-sheet")
    }

    private func unarchive(_ chat: Companion.ChatSummary) {
        Task {
            _ = try? await store.setArchived(false, chat: chat.id)
            chats?.removeAll { $0.id == chat.id }
            await store.loadChats()
        }
    }
}


/// The list's search: on a wide screen a field of our own across the top of the column;
/// otherwise iOS's search drawer under the title.
private struct ListSearch: ViewModifier {
    let wide: Bool
    @Binding var text: String
    let prompt: String

    func body(content: Content) -> some View {
        // Always place the search field inside the list itself (\.listSearchField) so it aligns
        // cleanly with the cards' left and right edges (including beside the Duo's side rail).
        content.environment(\.listSearchField, AnyView(ListSearchField(text: $text, prompt: prompt)))
    }
}

/// The list's search field: a capsule aligned to the exact width of the cards below it.
struct ListSearchField: View {
    @Binding var text: String
    let prompt: String

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField(prompt, text: $text)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .accessibilityIdentifier("list-search")
            if !text.isEmpty {
                Button { text = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear text")
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
        .background(Capsule().fill(Color(uiColor: .tertiarySystemFill)))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("list-search-bar")
    }
}

private struct WideListHeader<Header: View>: ViewModifier {
    let on: Bool
    @ViewBuilder var header: Header

    func body(content: Content) -> some View {
        if on {
            content
                .toolbar(.hidden, for: .navigationBar)
                .safeAreaInset(edge: .top, spacing: 0) {
                    header
                        .padding(.horizontal, 16)
                        .frame(height: ChatListView.conversationBarHeight)
                        .frame(maxWidth: .infinity)
                        // Solid, so the list scrolling under it doesn't show through.
                        .background(Color(uiColor: .systemBackground))
                }
        } else {
            content
        }
    }
}

/// List or cards: two small buttons, the chosen one filled.
struct ListLayoutToggle: View {
    @Binding var cards: Bool

    var body: some View {
        HStack(spacing: 2) {
            option(false, "list.bullet", "Show as List")
            option(true, "square.grid.2x2", "Show as Cards")
        }
        .padding(3)
        .background(Capsule().fill(Color(uiColor: .tertiarySystemFill)))
    }

    private func option(_ value: Bool, _ symbol: String, _ label: String) -> some View {
        Button { withAnimation(.easeOut(duration: 0.2)) { cards = value } } label: {
            Image(systemName: symbol)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(cards == value ? Color.white : .secondary)
                .frame(width: 34, height: 28)
                .background(Capsule().fill(cards == value ? Color.accentColor : .clear))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityAddTraits(cards == value ? .isSelected : [])
        .accessibilityIdentifier(value ? "layout-cards" : "layout-list")
    }
}
