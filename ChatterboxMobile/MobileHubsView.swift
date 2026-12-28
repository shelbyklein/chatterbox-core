import SwiftUI

/// iOS & open-Duo Hubs view (Phase 3): replaces the legacy Studios tab with vertical Hubs
/// (PlayCase, USA Archery, SKD, iOS Apps, …), By Playbook views (WordPress Sites), Hub Agents,
/// Spaces with custom icons & Playbook pills, Hub/Space CONTEXT.md viewer/editor, and live threads.
struct MobileHubsView: View {
    @Environment(MobileStore.self) private var store
    @Environment(\.horizontalSizeClass) private var sizeClass

    @Binding var selectedHubID: UUID?
    @Binding var selectedSpaceID: String?
    let search: String
    let listSearchField: AnyView?
    let listMode: Bool
    let selectedChat: ThreadListing.ID?
    let isNewReply: (Companion.ChatSummary, MobileStore) -> Bool
    let open: (Companion.ChatSummary, MobileStore) -> Void
    let openAgentChat: (UUID) -> Void
    let startNewThread: (_ hubID: UUID, _ spaceFolder: String?) -> Void
    /// A thread by ID, even one its Mac doesn't list yet.
    let openByID: (UUID, MobileStore) -> Void
    /// A chat in a Space without any, main from its first message.
    let startMain: (_ hubID: UUID, _ space: Companion.HubSpaceSummary, MobileStore) -> Void
    let setMain: (Companion.ChatSummary, MobileStore, Bool) -> Void
    let askMain: (MobileMainRequest) -> Void
    let chatActions: (Companion.ChatSummary, MobileStore) -> AnyView

    @State private var spacesExpanded = true
    @AppStorage("mobileHubSpacesAsPills") private var spacesAsPills = true
    @State private var showAllThreads = false
    @State private var viewingContext: ContextTarget? = nil
    @State private var newSpaceHub: NewSpaceTarget? = nil
    /// A Space made from the Hubs index, selected once its Hub opens (opening resets the Space).
    @State private var pendingSpaceID: String? = nil

    private struct NewSpaceTarget: Identifiable {
        let id: UUID
        let name: String
        let owner: MobileStore
    }

    private struct ContextTarget: Identifiable {
        let id = UUID()
        let hubID: UUID
        let spaceFolder: String?
        let owner: MobileStore
    }

    /// The Mac in use, then the other paired ones.
    private var stores: [MobileStore] { [store] + otherStores }
    private var otherStores: [MobileStore] { (store.hosts?.paired ?? []).filter { $0 !== store } }
    private var cardColumns: [GridItem] {
        [GridItem(.adaptive(minimum: sizeClass == .regular ? 175 : 155), spacing: 10, alignment: .top)]
    }
    private var spaceColumns: [GridItem] {
        [GridItem(.adaptive(minimum: sizeClass == .regular ? 155 : 145), spacing: 10, alignment: .top)]
    }
    private var needle: String { search.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        let hubs = HostedHub.merge(stores)
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                if let listSearchField { listSearchField }
                if let problem = store.problem {
                    MobileProblemCard(problem, updated: store.chatsUpdatedAt) {
                        await store.loadChats(force: true)
                        await store.loadHubs(force: true)
                    }
                }
                ForEach(otherStores, id: \.computerKey) { mac in
                    if mac.problem != nil {
                        Label(mac.computerLabel + " offline · Last known threads", systemImage: "wifi.slash")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                if !needle.isEmpty {
                    searchResults(hubs)
                } else if let hub = selectedHubID.flatMap({ id in hubs.first { $0.id == id } }) {
                    hubDetail(hub, among: hubs)
                } else if hubs.isEmpty {
                    if store.hasRefreshedChats {
                        ContentUnavailableView(
                            "No Hubs Yet",
                            systemImage: store.viewIcon(.hubs),
                            description: Text("Hubs you organize on your Mac show up here.")
                        )
                        .padding(.top, 48)
                    } else {
                        ProgressView().frame(maxWidth: .infinity).padding(.top, 60)
                    }
                } else {
                    hubIndex(hubs)
                }
            }
            .padding(16)
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .accessibilityIdentifier("hubs-workspace")
        .task {
            if store.hubList == nil { await store.loadHubs() }
            let agentHost = store.hosts?.primaryStudioHost ?? store
            if agentHost.latestAgents == nil { _ = try? await agentHost.loadAgents() }
            if agentHost !== store, store.latestAgents == nil { _ = try? await store.loadAgents() }
        }
        // The Mac in use loads its Hubs with its sessions; the others' come from here.
        .task(id: otherStores.map { "\($0.computerKey)|\($0.chatListRevision)" }) {
            for mac in otherStores { await mac.loadHubs() }
        }
        .onChange(of: selectedHubID) { _, _ in
            selectedSpaceID = pendingSpaceID
            pendingSpaceID = nil
            showAllThreads = false
        }
        .sheet(item: $viewingContext) { target in
            MobileHubContextSheet(hubID: target.hubID, spaceFolder: target.spaceFolder)
                .environment(target.owner)
        }
        .sheet(item: $newSpaceHub) { target in
            MobileNewSpaceSheet(hubID: target.id, hubName: target.name) { space in
                spacesExpanded = true
                if selectedHubID == target.id {
                    filterSpace(space.id)
                } else {
                    pendingSpaceID = space.id
                    withAnimation(.easeOut(duration: 0.2)) { selectedHubID = target.id }
                }
            }
            .environment(target.owner)
        }
    }

    // MARK: - Hub Index

    private func hubIndex(_ hubs: [HostedHub]) -> some View {
        let verticalHubs = hubs.filter { !$0.hub.isPlaybookView }
        let playbookHubs = hubs.filter(\.hub.isPlaybookView)
        return VStack(alignment: .leading, spacing: 20) {
            if !verticalHubs.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    Text("HUBS")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 4)
                    LazyVGrid(columns: cardColumns, spacing: 10) {
                        ForEach(verticalHubs) { hub in
                            hubIndexCard(hub)
                        }
                    }
                }
            }
            if !playbookHubs.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    Text("BY PLAYBOOK")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 4)
                    LazyVGrid(columns: cardColumns, spacing: 10) {
                        ForEach(playbookHubs) { hub in
                            hubIndexCard(hub)
                        }
                    }
                }
            }
        }
    }

    private func hubIndexCard(_ hosted: HostedHub) -> some View {
        let hub = hosted.hub, threads = hosted.threads
        let waiting = threads.filter(\.chat.isWaitingOnYou).count
        let working = threads.filter { $0.chat.isRunning && !$0.owner.isStale }.count
        let newCount = threads.filter { isNewReply($0.chat, $0.owner) }.count
        let badge = waiting > 0 ? waiting : newCount
        return Button {
            withAnimation(.easeOut(duration: 0.2)) { selectedHubID = hub.id }
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .center, spacing: 8) {
                    Image(systemName: hub.isPlaybookView ? "books.vertical" : "atom")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    if working > 0 {
                        Circle()
                            .fill(Color.green)
                            .frame(width: 7, height: 7)
                    }
                    if badge > 0 {
                        Text("\(badge)")
                            .font(.caption2.weight(.bold).monospacedDigit())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(waiting > 0 ? Color.orange : Color.accentColor))
                    }
                }
                Text(hub.name)
                    .font(.headline)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                if let summary = hub.summary, !summary.isEmpty {
                    Text(summary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Spacer(minLength: 2)
                Text("\(hub.spaces.count) space\(hub.spaces.count == 1 ? "" : "s") · \(threads.count) thread\(threads.count == 1 ? "" : "s")")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            .padding(14)
            .frame(maxWidth: .infinity, minHeight: 108, alignment: .topLeading)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
        .opacity(store.isStale ? 0.3 : 1)
        .accessibilityIdentifier("hub-card-\(hub.name)")
        .contextMenu {
            if !hub.isPlaybookView {
                Button {
                    newSpaceHub = NewSpaceTarget(id: hub.id, name: hub.name, owner: hosted.owner)
                } label: {
                    Label("New Space\u{2026}", systemImage: "folder.badge.plus")
                }
                Button {
                    startNewThread(hub.id, nil)
                } label: {
                    Label("New Thread in \(hub.name)", systemImage: "square.and.pencil")
                }
            }
            Button {
                viewingContext = ContextTarget(hubID: hub.id, spaceFolder: nil, owner: hosted.owner)
            } label: {
                Label("View CONTEXT.md", systemImage: "doc.text")
            }
        }
    }

    // MARK: - Hub Detail

    private func hubDetail(_ hosted: HostedHub, among hubs: [HostedHub]) -> some View {
        let hub = hosted.hub
        let activeSpace = selectedSpaceID.flatMap { sid in hub.spaces.first { $0.id == sid } }
        let allFamilies = HostedHub.families(activeSpace.map { space in
            let ids = Set(hosted.threads(in: space).map(\.id))
            return hosted.threads.filter { ids.contains($0.id) }
        } ?? hosted.threads)
        // The open Space's main thread has its own section, above the others.
        let main = activeSpace.flatMap { hosted.mains[$0.id] }
        let mainFamily = main.flatMap { main in allFamilies.first { $0.id == main.threadID } }
        let families = allFamilies.filter { $0.id != main?.threadID }
        let visibleFamilies = showAllThreads ? families : Array(families.prefix(20))
        let hubAgents = resolvedAgents(for: hub)

        return VStack(alignment: .leading, spacing: 14) {
            // Back bar + Hub actions
            HStack(spacing: 10) {
                Button {
                    withAnimation(.easeOut(duration: 0.2)) { selectedHubID = nil }
                } label: {
                    Label("Hubs", systemImage: "chevron.left")
                        .font(.subheadline.weight(.semibold))
                        .frame(minHeight: 40)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color.accentColor)
                .accessibilityIdentifier("hubs-index")

                Spacer()

                Button {
                    viewingContext = ContextTarget(hubID: hub.id, spaceFolder: nil, owner: hosted.owner)
                } label: {
                    Image(systemName: "doc.text")
                        .font(.body)
                        .frame(width: 40, height: 40)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .accessibilityLabel("View \(hub.name) CONTEXT.md")

                if !hub.isPlaybookView {
                    Button {
                        startNewThread(hub.id, nil)
                    } label: {
                        Image(systemName: "plus")
                            .font(.title3)
                            .frame(width: 40, height: 40)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.accentColor)
                    .accessibilityLabel("New thread in \(hub.name)")
                    .accessibilityIdentifier("hub-new-thread")
                }
            }

            // Hub title & summary
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(hub.name)
                        .font(.title2.weight(.bold))
                        .lineLimit(1)
                    Text(hub.isPlaybookView ? "Playbook" : "Hub")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.primary.opacity(0.08)))
                }
                if let summary = hub.summary, !summary.isEmpty {
                    Text(summary)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            .padding(.horizontal, 2)

            // Hub-scoped Agents row
            if !hubAgents.isEmpty {
                hubAgentsStrip(hubAgents)
            }

            if !hub.spaces.isEmpty || !hub.isPlaybookView {
                VStack(alignment: .leading, spacing: 6) {
                    spacesHeader(hosted, filtered: activeSpace != nil)
                    if spacesExpanded && hub.spaces.isEmpty {
                        Text("No Spaces yet. Add one for each area of work, like Website or Marketing.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 2)
                    } else if spacesExpanded {
                        if spacesAsPills {
                            AboutFlow(spacing: 6) { spaceButtons(in: hosted, among: hubs) }
                        } else {
                            LazyVGrid(columns: spaceColumns, spacing: 10) { spaceButtons(in: hosted, among: hubs) }
                        }
                    }
                }
            }

            if let activeSpace {
                if let main { mainSection(main, family: mainFamily) }
                else if hosted.mainSpaces.contains(activeSpace.id), !families.isEmpty { chooseMain(families, for: activeSpace) }
            }

            // Keep the selected Space's actions beside its thread count even when Spaces is closed.
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    Text(main != nil ? "Other threads" : activeSpace.map { "\($0.name) Threads" } ?? "Threads")
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                        .accessibilityAddTraits(.isHeader)
                    Text("\(families.count)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .fixedSize()
                    Spacer(minLength: 0)
                    if let activeSpace, let folder = activeSpace.folder {
                        Button {
                            viewingContext = ContextTarget(hubID: hub.id, spaceFolder: folder, owner: hosted.owner(of: activeSpace))
                        } label: {
                            Image(systemName: "doc.text")
                                .font(.body)
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("View guide for \(activeSpace.name)")
                        .accessibilityIdentifier("space-guide")

                        if !hub.isPlaybookView, hosted.owner(of: activeSpace) === store {
                            Button {
                                startNewThread(hub.id, folder)
                            } label: {
                                Image(systemName: "plus")
                                    .font(.title3)
                                    .frame(width: 44, height: 44)
                                    .contentShape(Rectangle())
                            }
                            .foregroundStyle(Color.accentColor)
                            .accessibilityLabel("New thread in \(activeSpace.name)")
                            .accessibilityIdentifier("space-new-thread")
                        }
                    }
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 2)

                if families.isEmpty {
                    Text(main != nil ? "No other threads in this Space." : activeSpace != nil ? "No active threads in this Space yet." : "No active threads in this Hub yet.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.vertical, 28)
                } else {
                    threadsList(visibleFamilies, showSpacePill: activeSpace == nil)
                    if !showAllThreads && families.count > visibleFamilies.count {
                        Button {
                            withAnimation(.easeOut(duration: 0.2)) { showAllThreads = true }
                        } label: {
                            Text("Show all \(families.count) threads")
                                .font(.subheadline.weight(.medium))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 10)
                                .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(Color.accentColor)
                    }
                }
            }
        }
    }

    private func hubAgentsStrip(_ agents: [Companion.Agent]) -> some View {
        let agentHost = store.hosts?.primaryStudioHost ?? store
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 14) {
                ForEach(agents) { agent in
                    MobileHubAgentCircle(agent: agent) {
                        openAgentChat(agent.sessionID)
                    }
                    .environment(agentHost)
                }
            }
            .padding(.horizontal, 2)
        }
    }

    private func spacesHeader(_ hosted: HostedHub, filtered: Bool) -> some View {
        let hub = hosted.hub
        let count = hub.spaces.count
        return HStack(spacing: 8) {
            Button {
                withAnimation(.easeOut(duration: 0.18)) { spacesExpanded.toggle() }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: spacesExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                    Text("Spaces").font(.subheadline.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.75)
                    Text("\(count)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .accessibilityValue(spacesExpanded ? "Expanded" : "Collapsed")
            .accessibilityIdentifier("hub-spaces-disclosure")
            Spacer(minLength: 0)
            if filtered {
                Button("Show All") { filterSpace(nil) }
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Color.accentColor)
                    .frame(minHeight: 44)
            }
            if spacesExpanded && count > 0 {
                HStack(spacing: 0) {
                    layoutOption(pills: true)
                    layoutOption(pills: false)
                }
                .padding(.horizontal, 3)
                .background(Capsule().fill(Color(uiColor: .tertiarySystemFill)).padding(.vertical, 4))
            }
            if !hub.isPlaybookView {
                Button {
                    newSpaceHub = NewSpaceTarget(id: hub.id, name: hub.name, owner: hosted.owner)
                } label: {
                    Image(systemName: "plus")
                        .font(.subheadline.weight(.semibold))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .foregroundStyle(Color.accentColor)
                .accessibilityLabel("New Space in \(hub.name)")
                .accessibilityIdentifier("hub-new-space")
            }
        }
        .buttonStyle(.plain)
    }

    private func layoutOption(pills: Bool) -> some View {
        let selected = spacesAsPills == pills
        return Button {
            withAnimation(.easeOut(duration: 0.18)) { spacesAsPills = pills }
        } label: {
            Image(systemName: pills ? "capsule" : "square.grid.2x2")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(selected ? Color(uiColor: .systemBackground) : .secondary)
                .frame(width: 44, height: 30)
                .background(selected ? Color.primary : .clear, in: Capsule())
                .frame(height: 44).contentShape(Rectangle())
        }
        .accessibilityLabel(pills ? "Compact Space pills" : "Full Space cards")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier(pills ? "hub-spaces-pills" : "hub-spaces-cards")
    }

    // MARK: - Main thread

    /// Opening a Space shows it and goes to its main thread, or to a new chat in one without
    /// threads. Back returns here, with the Space's other threads showing.
    private func choose(_ space: Companion.HubSpaceSummary, in hosted: HostedHub, among hubs: [HostedHub]) {
        filterSpace(space.id)
        if let main = hosted.mains[space.id] {
            if let chat = main.chat { open(chat, main.owner) } else { openByID(main.id, main.owner) }
            return
        }
        let owner = hosted.owner(of: space), key = HostedHub.spaceKey(space)
        // Only when every paired Mac's threads are known: one that isn't could have the main thread.
        guard hosted.mainSpaces.contains(space.id), hosted.threads(in: space).isEmpty, !owner.isStale,
              stores.allSatisfy({ $0.hubList != nil && $0.chatList != nil }), space.folder != nil,
              let home = hubs.first(where: { !$0.hub.isPlaybookView && $0.hub.spaces.contains { HostedHub.spaceKey($0) == key } }) else { return }
        startMain(home.id, space, owner)
    }

    private func mainSection(_ main: HostedMain, family: HostedChatFamily?) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Main thread")
                .font(.subheadline.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("space-main-heading")
                .padding(.horizontal, 2)
            if let family {
                threadsList([family], showSpacePill: false, wide: true)
                if let chat = main.chat, chat.isSpaceMain {
                    if let fresh = chat.freshStart {
                        Text(fresh.failed.map { "Start Fresh stopped. " + $0 } ?? "Starting fresh: bringing STATUS.md up to date\u{2026}")
                            .font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 2)
                    } else {
                        Button { askMain(.init(kind: .fresh, chat: chat, owner: main.owner)) } label: {
                            Label("Start Fresh\u{2026}", systemImage: "arrow.counterclockwise")
                                .font(.footnote.weight(.medium))
                                .padding(.horizontal, 12).frame(minHeight: 32)
                                .background(Capsule().fill(Color(uiColor: .secondarySystemGroupedBackground)))
                                .frame(minHeight: 44).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                        .disabled(chat.isRunning)
                        .accessibilityIdentifier("space-start-fresh")
                    }
                }
            } else {
                // Made for this Space, nothing written in it yet.
                Button { openByID(main.id, main.owner) } label: {
                    Label("New chat. Your first message makes it the main thread.", systemImage: "square.and.pencil")
                        .font(.subheadline)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("space-main-empty")
            }
        }
    }

    /// Threads, none of them main: suggests the most recent. Nothing is chosen on its own.
    @ViewBuilder
    private func chooseMain(_ families: [HostedChatFamily], for space: Companion.HubSpaceSummary) -> some View {
        let candidates = families.filter { $0.family.parent.canBeMain == true }.sorted { $0.family.parent.updatedAt > $1.family.parent.updatedAt }
        if let suggested = candidates.first {
            VStack(alignment: .leading, spacing: 8) {
                Text("Choose a main thread").font(.subheadline.weight(.semibold))
                Text("Opening \(space.name) will go to it. Suggested: \u{201C}\(suggested.family.parent.title)\u{201D}, the most recent.")
                    .font(.footnote).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 10) {
                    Button("Use It") { setMain(suggested.family.parent, suggested.owner, true) }
                        .accessibilityLabel("Make \(suggested.family.parent.title) the main thread")
                        .accessibilityIdentifier("choose-main-suggested")
                    if candidates.count > 1 {
                        Menu("Another\u{2026}") {
                            ForEach(candidates.dropFirst()) { item in
                                Button(item.family.parent.title) { setMain(item.family.parent, item.owner, true) }
                            }
                        }
                        .accessibilityIdentifier("choose-main-another")
                    }
                }
                .buttonStyle(.bordered)
                .font(.footnote.weight(.medium))
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.22), style: StrokeStyle(lineWidth: 1, dash: [5, 4])))
        }
    }

    private func filterSpace(_ id: String?) {
        withAnimation(.easeOut(duration: 0.16)) {
            selectedSpaceID = id
            showAllThreads = false
        }
    }

    private func spaceButtons(in hosted: HostedHub, among hubs: [HostedHub]) -> some View {
        let hub = hosted.hub
        return ForEach(hub.spaces) { space in
            let threads = hosted.threads(in: space), owner = hosted.owner(of: space)
            let selected = selectedSpaceID == space.id
            Button {
                if selected { filterSpace(nil) } else { choose(space, in: hosted, among: hubs) }
            } label: {
                if spacesAsPills {
                    spacePill(space, count: threads.count, selected: selected).environment(owner)
                } else {
                    spaceCard(space, threads: threads, isSelected: selected, owner: owner)
                }
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityIdentifier("hub-space-\(space.id)")
            .contextMenu {
                if let folder = space.folder {
                    if !hub.isPlaybookView, owner === store {
                        Button {
                            startNewThread(hub.id, folder)
                        } label: {
                            Label("New Thread in \(space.name)", systemImage: "square.and.pencil")
                        }
                    }
                    Button {
                        viewingContext = ContextTarget(hubID: hub.id, spaceFolder: folder, owner: owner)
                    } label: {
                        Label("View CONTEXT.md", systemImage: "doc.text")
                    }
                }
            }
        }
    }

    private func spacePill(_ space: Companion.HubSpaceSummary, count: Int, selected: Bool) -> some View {
        HStack(spacing: 6) {
            MobileHubSpaceIcon(folder: space.folder, iconSymbol: space.iconSymbol, iconRevision: space.iconRevision, size: 16)
                .accessibilityHidden(true)
            Text(space.name).font(.subheadline.weight(selected ? .semibold : .medium)).lineLimit(1)
            if count > 0 {
                Text("\(count)").font(.caption.monospacedDigit()).opacity(0.7).fixedSize()
            }
        }
        .padding(.horizontal, 12)
        .frame(maxWidth: 260, minHeight: 36)
        .foregroundStyle(selected ? Color(uiColor: .systemBackground) : .primary)
        .background(selected ? Color.primary : Color(uiColor: .secondarySystemGroupedBackground), in: Capsule())
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.75))
        .contentShape(Capsule())
    }

    private func spaceCard(_ space: Companion.HubSpaceSummary, threads: [HostedThread], isSelected: Bool, owner: MobileStore) -> some View {
        let waiting = threads.filter(\.chat.isWaitingOnYou).count
        let working = threads.filter { $0.chat.isRunning && !$0.owner.isStale }.count
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                MobileHubSpaceIcon(folder: space.folder, iconSymbol: space.iconSymbol, iconRevision: space.iconRevision)
                    .environment(owner)
                Spacer(minLength: 2)
                if working > 0 {
                    Circle().fill(Color.green).frame(width: 6, height: 6)
                }
                if waiting > 0 {
                    Text("\(waiting)")
                        .font(.caption2.weight(.bold).monospacedDigit())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(Capsule().fill(Color.orange))
                }
            }
            Text(space.name)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
            HStack(spacing: 6) {
                if let pb = space.playbooks?.first {
                    Text(pb)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(Capsule().fill(Color.primary.opacity(0.06)))
                        .lineLimit(1)
                } else if let role = space.role, !role.isEmpty {
                    Text(role)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 2)
                Text("\(threads.count)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(isSelected ? Color.primary.opacity(0.45) : Color.clear, lineWidth: 1.5)
        )
        .opacity(store.isStale ? 0.3 : 1)
    }

    // MARK: - Threads List / Cards

    @ViewBuilder
    private func threadsList(_ families: [HostedChatFamily], showSpacePill: Bool, wide: Bool = false) -> some View {
        if listMode {
            LazyVStack(spacing: 0) {
                ForEach(families) { item in
                    let family = item.family, owner = item.owner
                    VStack(alignment: .leading, spacing: 6) {
                        if showSpacePill, let space = family.parent.spaceName, !space.isEmpty {
                            Text(space)
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(Capsule().fill(Color.primary.opacity(0.06)))
                                .padding(.leading, 26)
                        }
                        ChatRow(chat: family.parent) { open(family.parent, owner) }
                            .contextMenu { chatActions(family.parent, owner) }
                        if !family.children.isEmpty {
                            MobileSidequestIcons(quests: family.children) { open($0, owner) }
                                .opacity(owner.isStale ? 0.3 : 1)
                                .padding(.leading, 26)
                        }
                    }
                    .padding(12)
                    .environment(owner)
                    if item.id != families.last?.id {
                        Divider().padding(.leading, 38)
                    }
                }
            }
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        } else {
            let cardExpansion = MobileCardFamilyExpansion.shared
            MobileAdaptiveCardGrid(
                items: families,
                columns: wide ? [GridItem(.flexible(), alignment: .top)] : cardColumns,
                spacing: 10,
                isFullWidth: { item in
                    !item.family.children.isEmpty && cardExpansion.isExpanded(item.family.parent.id, host: item.owner.computerKey)
                }
            ) { item in
                let family = item.family, owner = item.owner
                let chat = family.parent
                let selected = sizeClass == .regular && selectedChat == item.id
                let childWaiting = family.children.contains(where: \.isWaitingOnYou)
                let childWorking = !owner.isStale && family.children.contains(where: \.isRunning)
                let childUnread = family.children.contains { isNewReply($0, owner) }
                let workingTint = family.children.first(where: \.isRunning).map { MobileConversationStyle.accent(for: $0.displayBackend) } ?? .secondary
                let displayChat: Companion.ChatSummary = {
                    var copy = chat
                    // Keep `project` nil on Hub thread cards so `ChatCard` shows the actual
                    // thread title instead of overwriting every thread with its Space name.
                    copy.project = nil
                    if family.children.contains(where: \.isRunning) { copy.isRunning = true }
                    if !copy.isRunning, childWaiting { copy.isWaitingOnYou = true }
                    return copy
                }()
                let spaceLabel = showSpacePill ? chat.spaceName : nil
                if family.children.isEmpty {
                    ChatCard(chat: displayChat, showsThumbnail: false, selected: selected,
                             isNew: isNewReply(chat, owner), status: spaceLabel) { open(chat, owner) }
                        .contextMenu { chatActions(chat, owner) }
                        .environment(owner)
                } else {
                    let expanded = cardExpansion.isExpanded(chat.id, host: owner.computerKey)
                    MobileFamilyCard(
                        parentID: chat.id,
                        childCount: family.children.count,
                        expanded: expanded,
                        selected: selected,
                        cornerRadius: 16,
                        borderOpacity: 0.06,
                        hasWaitingChild: childWaiting,
                        hasWorkingChild: childWorking,
                        hasUnreadChild: childUnread,
                        workingTint: workingTint,
                        accessibilityID: "family-\(chat.id.uuidString)",
                        onToggle: { cardExpansion.toggle(chat.id, host: owner.computerKey) }
                    ) {
                        ChatCard(chat: displayChat, showsThumbnail: false, selected: selected,
                                 isNew: isNewReply(chat, owner), status: spaceLabel, embedded: true) { open(chat, owner) }
                            .contextMenu { chatActions(chat, owner) }
                    } nested: {
                        MobileSidequestIcons(quests: family.children, fullWidth: true) { open($0, owner) }
                    }
                    .environment(owner)
                }
            }
        }
    }

    // MARK: - Search across Hubs, Spaces, and Threads

    private func searchResults(_ hubs: [HostedHub]) -> some View {
        let words = needle.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        let matchedHubs = hubs.filter { hosted in
            let hub = hosted.hub
            let hay = ([hub.name, hub.summary ?? ""] + hub.spaces.map(\.name)).joined(separator: " ").lowercased()
            return words.allSatisfy(hay.contains)
        }
        var seen: Set<ThreadListing.ID> = []
        let matchedThreads = hubs.flatMap(\.threads).filter { thread in
            guard seen.insert(thread.id).inserted else { return false }
            let chat = thread.chat
            let hay = [chat.title, chat.hubName ?? "", chat.spaceName ?? "", chat.project ?? "", chat.subtitle ?? ""]
                .joined(separator: " ").lowercased()
            return words.allSatisfy(hay.contains)
        }.sorted { $0.chat.updatedAt > $1.chat.updatedAt }

        return VStack(alignment: .leading, spacing: 16) {
            if !matchedHubs.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("HUBS").font(.caption.weight(.semibold)).foregroundStyle(.secondary).padding(.horizontal, 4)
                    LazyVGrid(columns: cardColumns, spacing: 10) {
                        ForEach(matchedHubs) { hub in hubIndexCard(hub) }
                    }
                }
            }
            if !matchedThreads.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("THREADS").font(.caption.weight(.semibold)).foregroundStyle(.secondary).padding(.horizontal, 4)
                    threadsList(HostedHub.families(matchedThreads), showSpacePill: true)
                }
            }
            if matchedHubs.isEmpty && matchedThreads.isEmpty {
                ContentUnavailableView.search(text: needle)
                    .padding(.top, 40)
            }
        }
    }

    // MARK: - Helpers

    private func resolvedAgents(for hub: Companion.HubSummary) -> [Companion.Agent] {
        guard let ids = hub.agentIDs, !ids.isEmpty else { return [] }
        let wanted = Set(ids)
        let combined = (store.latestAgents?.agents ?? []) + ((store.hosts?.primaryStudioHost.latestAgents?.agents) ?? [])
        var seen = Set<UUID>()
        return combined.filter { wanted.contains($0.id) && seen.insert($0.id).inserted }
    }
}

/// Renders a Hub-scoped Agent circle with its real avatar photo (matching Activity's Agents row).
private struct MobileHubAgentCircle: View {
    @Environment(MobileStore.self) private var store
    let agent: Companion.Agent
    let open: () -> Void
    @State private var avatar: UIImage?

    var body: some View {
        Button(action: open) {
            VStack(spacing: 5) {
                ZStack {
                    Circle()
                        .fill(Color(uiColor: .secondarySystemGroupedBackground))
                        .frame(width: 48, height: 48)
                    if let avatar {
                        Image(uiImage: avatar)
                            .resizable()
                            .scaledToFill()
                            .frame(width: 48, height: 48)
                            .clipShape(Circle())
                    } else {
                        Image(systemName: "person.crop.circle.fill")
                            .font(.title2)
                            .foregroundStyle(.secondary)
                    }
                }
                .overlay(
                    Circle()
                        .strokeBorder(Color.primary.opacity(0.16), lineWidth: 1.5)
                )
                Text(agent.name)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .frame(maxWidth: 68)
            }
        }
        .buttonStyle(.plain)
        .opacity(store.isStale ? 0.3 : 1)
        .task(id: "\(agent.id)|\(agent.avatarUpdatedAt?.timeIntervalSince1970 ?? 0)") {
            avatar = await store.agentAvatar(agent.id, updatedAt: agent.avatarUpdatedAt)
        }
    }
}

/// Renders a Hub Space's custom image icon (cached via MobileImageCache), custom SF Symbol, or default folder.
private struct MobileHubSpaceIcon: View {
    @Environment(MobileStore.self) private var store
    let folder: String?
    let iconSymbol: String?
    let iconRevision: String?
    var size: CGFloat = 24
    @State private var image: UIImage?

    private var cacheKey: String? {
        guard let folder, let rev = iconRevision, !rev.isEmpty else { return nil }
        return "space-icon|\(folder)|\(rev)"
    }

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size, height: size)
                    .clipShape(RoundedRectangle(cornerRadius: size / 4, style: .continuous))
            } else {
                Image(systemName: iconSymbol ?? "folder")
                    .font(size < 24 ? .footnote.weight(.medium) : .subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
                    .frame(width: size, height: size)
            }
        }
        .task(id: cacheKey) {
            guard let folder, let key = cacheKey else { image = nil; return }
            if let hit = store.imageCache.memoryImage(key, maxPixels: 96) {
                image = hit
                return
            }
            if let cached = await store.imageCache.loadImage(key, maxPixels: 96) {
                image = cached
                return
            }
            do {
                try await MobileImageGate.shared.acquire()
            } catch {
                return
            }
            defer { Task { await MobileImageGate.shared.release() } }
            guard !Task.isCancelled else { return }
            if let data = await store.spaceIconData(folder: folder) {
                image = await store.imageCache.store(data, as: key, maxPixels: 96)
            }
        }
    }
}

/// In-app CONTEXT.md reader & editor sheet for any Hub or Space on iPhone and Duo.
/// A new Space's name (and optional role), made in a Hub through the selected Mac and carried to
/// the others by the workspace sync (POST /v1/hubs/<id>/spaces,
/// the Mac's own Create Space) and handed back already listed in the store's Hubs.
struct MobileNewSpaceSheet: View {
    @Environment(MobileStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let hubID: UUID
    let hubName: String
    let created: (Companion.HubSpaceSummary) -> Void

    @State private var name = ""
    @State private var role = ""
    @State private var saving = false
    @State private var error: String?
    @FocusState private var naming: Bool

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Space name", text: $name, prompt: Text("e.g. Website, Marketing"))
                        .focused($naming)
                        .submitLabel(.done)
                        .onSubmit(create)
                        .accessibilityIdentifier("new-space-name")
                    TextField("Role (optional)", text: $role, prompt: Text("Role (optional), e.g. iOS App"))
                        .submitLabel(.done)
                        .onSubmit(create)
                        .accessibilityIdentifier("new-space-role")
                } footer: {
                    Text((store.hosts?.paired.count ?? 1) > 1
                         ? "Makes a folder with its own CONTEXT.md in \(hubName), synced between your Macs."
                         : "Makes a folder with its own CONTEXT.md in \(hubName).")
                        .accessibilityIdentifier("new-space-note")
                }
                if let error {
                    Section {
                        Label(error, systemImage: "exclamationmark.triangle")
                            .font(.footnote)
                            .foregroundStyle(.orange)
                            .accessibilityIdentifier("new-space-error")
                    }
                }
            }
            .navigationTitle("New Space")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if saving {
                        ProgressView()
                    } else {
                        Button("Create", action: create)
                            .disabled(trimmedName.isEmpty)
                            .accessibilityIdentifier("new-space-create")
                    }
                }
            }
            .interactiveDismissDisabled(saving)
        }
        .presentationDetents([.medium, .large])
        .onAppear { naming = true }
    }

    private func create() {
        guard !trimmedName.isEmpty, !saving else { return }
        saving = true
        error = nil
        let role = role.trimmingCharacters(in: .whitespacesAndNewlines)
        Task { @MainActor in
            defer { saving = false }
            do {
                let space = try await store.createSpace(hubID: hubID, name: trimmedName, role: role.isEmpty ? nil : role)
                dismiss()
                created(space)
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

struct MobileHubContextSheet: View {
    @Environment(MobileStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let hubID: UUID
    let spaceFolder: String?

    @State private var doc: Companion.HubContextDocument?
    @State private var draft = ""
    @State private var editing = false
    @State private var saving = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Group {
                if let doc {
                    if editing {
                        TextEditor(text: $draft)
                            .font(.system(.body, design: .monospaced))
                            .padding(12)
                    } else {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 12) {
                                Text(doc.subtitle)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                MarkdownText(text: doc.content.isEmpty ? "_Empty guide — tap Edit to add notes._" : doc.content)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(16)
                        }
                    }
                } else if let error {
                    MobileProblemCard(error) { await load() }
                        .padding(24)
                } else {
                    ProgressView("Loading guide…")
                }
            }
            .navigationTitle(doc?.title ?? "CONTEXT.md")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(editing ? "Cancel" : "Done") {
                        if editing {
                            draft = doc?.content ?? ""
                            editing = false
                        } else {
                            dismiss()
                        }
                    }
                    .disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if doc != nil {
                        if editing {
                            Button(saving ? "Saving…" : "Save") { Task { await save() } }
                                .fontWeight(.semibold)
                                .disabled(saving)
                        } else {
                            Button("Edit") { editing = true }
                        }
                    }
                }
            }
            .task { await load() }
        }
    }

    private func load() async {
        error = nil
        do {
            let loaded = try await store.hubContext(hubID: hubID, spaceFolder: spaceFolder)
            doc = loaded
            draft = loaded.content
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func save() async {
        saving = true
        error = nil
        do {
            let saved = try await store.saveHubContext(hubID: hubID, spaceFolder: spaceFolder, content: draft)
            doc = saved
            draft = saved.content
            editing = false
        } catch {
            self.error = error.localizedDescription
        }
        saving = false
    }
}
