import AppKit
import SwiftUI

/// Two-tiered monochrome Hubs sidebar matching Studios:
/// - Tier 1 (left 160pt rail): Hubs and By Playbook views (`HubRail`)
/// - Tier 2 (resizable sidebar column): Selected Hub's header, Agents, Spaces, and Threads
///   (Hub > Space > Thread, each level backed by its own folder + CONTEXT.md).
/// Clicking any thread or Agent opens it in the wide right pane (`mainDetail`).
struct HubsSidebarView: View {
    var search: String = ""
    var clearSearch: () -> Void = {}
    var menu: (ChatSession) -> AnyView = { _ in AnyView(EmptyView()) }
    var onDeleteSession: ((ChatSession) -> Void)? = nil
    /// The other Mac's threads; nil reads them from the live connection.
    var peers: [ThreadListing]? = nil
    /// Tests: the Space to choose once the page is up, as clicking its pill does.
    var opens: String? = nil
    @Environment(AppModel.self) private var model
    @Environment(\.readerStyle) private var readerStyle
    private var showsLocal: Bool { !Flavor.studioConfigured || MacMachineFilter.shared.showsLocal }
    private var peerDirectory: [ThreadListing] {
        peers ?? (MacMachineFilter.shared.showsPeer ? StudioClient.shared.directory : [])
    }
    /// The other Mac's threads whatever the machine filter shows: where a Space's main thread is
    /// doesn't depend on it.
    private var allPeers: [ThreadListing] { peers ?? (Flavor.studioConfigured ? StudioClient.shared.directory : []) }
    private var agentModel: AgentModel { .shared }
    @State private var tagRegistry = ContextTags.load()
    @State private var agentsWidth: CGFloat = 0
    @State private var editingHub: Hub?
    @State private var isCreatingNew = false
    @State private var linkingHub: Hub?
    @State private var toolsHub: Hub?
    @State private var removingHub: Hub?
    @State private var editingMarkdownFile: EditableMarkdownFile?
    @State private var pickingIconFor: SpaceIconTarget?
    @State private var renamingSpace: RenameSpaceTarget?
    @State private var editingAgent: Companion.Agent?
    @State private var creatingAgentForHub: Hub?
    @State private var viewingAgentMemory: Companion.Agent?
    @State private var selectedSpaceFilter: String? = nil
    @State private var showAllThreads = false
    @State private var spacesExpanded = true
    @AppStorage("hubsSpacesCompactPills") private var spacesAsPills = true
    @AppStorage("hubsThreadsCards") private var threadsAsCards = true
    @State private var cachedHubSubfolders: (folder: String, items: [(name: String, path: String)]) = ("", [])

    private var verticalHubs: [Hub] { model.activeHubs.filter { $0.kind == .vertical } }
    private var smartHubs: [Hub] { model.activeHubs.filter { $0.kind == .tagBacked } }
    private var selectedHub: Hub? {
        if let id = model.selectedHubID, let match = model.activeHubs.first(where: { $0.id == id }) {
            return match
        }
        return model.activeHubs.first
    }

    var body: some View {
        HStack(spacing: 0) {
            hubRail
                .frame(width: ChatColumns.studioRailWidth)
            Divider()
            VStack(spacing: 0) {
                if let hub = selectedHub {
                    ScrollViewReader { proxy in
                        hubColumn(hub, proxy: proxy)
                    }
                    .id(hub.id)
                } else {
                    emptyColumn
                }
                ChatterboxProjectDock(menu: menu, onDelete: onDeleteSession)
            }
        }
        .onAppear {
            tagRegistry = ContextTags.load()
            if model.selectedHubID == nil { model.selectedHubID = model.activeHubs.first?.id }
            if agentModel.snapshot == nil { agentModel.refresh() }
        }
        .onChange(of: model.showingSettings) { _, showing in
            if !showing { tagRegistry = ContextTags.load() }
        }
        .sheet(item: $editingHub) { hub in
            HubEditorSheet(hub: hub, isNew: isCreatingNew, tags: tagRegistry.activeTags) { saved in
                saved.ensureFolderStructure()
                upsertHub(saved)
                model.selectedHubID = saved.id
            }
        }
        .sheet(item: $linkingHub) { hub in
            HubSpokePickerSheet(
                hub: hub,
                studios: model.activeStudios,
                projects: linkableStandaloneProjects(),
                onCreate: { name, role in _ = try model.createSpace(named: name, role: role, inHub: hub.id) }
            ) { spoke in
                addSpoke(spoke, to: hub.id)
            }
        }
        .sheet(item: $toolsHub) { hub in
            ToolsSheet.hub(hub)
                .environment(model)
        }
        .sheet(item: $editingMarkdownFile) { file in
            MarkdownFileEditorSheet(file: file)
        }
        .sheet(item: $pickingIconFor) { target in
            SpaceIconPickerSheet(target: target)
        }
        .sheet(item: $renamingSpace) { target in
            RenameSpaceSheet(target: target) { newName, newRole in
                applySpaceRename(target: target, name: newName, role: newRole)
            }
        }
        .sheet(item: $editingAgent) { agent in
            AgentEditorSheet(existing: agent, initialScope: nil, agentModel: agentModel)
                .environment(model)
        }
        .sheet(item: $creatingAgentForHub) { hub in
            AgentEditorSheet(
                existing: nil,
                initialScope: Companion.AgentScope(kind: "hub", scopeID: hub.id.uuidString, label: hub.name),
                agentModel: agentModel
            )
            .environment(model)
        }
        .sheet(item: $viewingAgentMemory) { agent in
            AgentMemorySheet(agent: agent, agentModel: agentModel)
        }
        .alert("Remove \(removingHub?.name ?? "") Hub?", isPresented: Binding(get: { removingHub != nil }, set: { if !$0 { removingHub = nil } })) {
            Button("Remove", role: .destructive) {
                if let hub = removingHub { removeHub(hub) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Removes this Hub from Chatterbox. Its folder on disk and all Spaces are kept intact.")
        }
    }

    // MARK: - Tier 1: Hub Rail (matches StudioRail)

    private var hubRail: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text("HUBS").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                    Spacer()
                    Button { scanAndImportHubs() } label: { Image(systemName: "arrow.clockwise").font(.caption) }
                        .buttonStyle(.borderless)
                        .help("Scan Hubs and Playbooks")
                    Button {
                        isCreatingNew = true
                        editingHub = Hub(name: "", kind: .vertical, folder: "")
                    } label: { Image(systemName: "plus") }
                        .buttonStyle(.borderless)
                        .help("New Hub")
                        .accessibilityLabel("New Hub")
                }
                .padding(.horizontal, 8).padding(.bottom, 4)

                ForEach(verticalHubs) { hub in railRow(hub) }

                if !smartHubs.isEmpty {
                    Text("BY PLAYBOOK")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.top, 12)
                        .padding(.bottom, 4)
                    ForEach(smartHubs) { hub in railRow(hub) }
                }
            }
            .padding(.horizontal, 8).padding(.vertical, 12)
        }
        .background(Color.primary.opacity(0.03))
        .accessibilityLabel("Hubs")
    }

    private func railRow(_ hub: Hub) -> some View {
        let selected = selectedHub?.id == hub.id
        return Button {
            model.selectedHubID = hub.id
            selectedSpaceFilter = nil
            showAllThreads = false
            let spokes = resolvedSpokes(for: hub)
            let threads = allHubThreads(for: hub, spokes: spokes)
            let client = StudioClient.shared
            if client.active, client.inChats, model.selectedID == nil,
               peerThreads(for: hub, spokes: spokes).contains(where: { $0.row.chat == client.selected }) { return }
            if let current = model.selectedID, threads.contains(where: { $0.session.id == current }) {
                return
            }
            if let latest = threads.first {
                model.selectedID = latest.session.id
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: hub.kind == .tagBacked ? "books.vertical" : "atom")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(width: 14)
                Text(hub.name)
                    .font(.callout)
                    .lineLimit(1)
                Spacer(minLength: 2)
                HubRailBadge(hub: hub, tagRegistry: tagRegistry, showsLocal: showsLocal,
                             peersWaiting: peersWaiting(in: hub))
            }
            .padding(.horizontal, 8).padding(.vertical, 6)
            .background(selected ? SessionMarks.selectedFill : .clear, in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .contextMenu {
            Button("New Hub Thread") { model.askNewChat(in: hub) }
            Divider()
            Button("Edit CONTEXT.md") {
                openHubContext(hub)
            }
            if hub.kind == .vertical {
                Button("Open brand/") {
                    hub.ensureFolderStructure()
                    NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: hub.brandDirectory)
                }
            }
            Button("Tools\u{2026}") { toolsHub = hub }
            Button("Edit Hub\u{2026}") { isCreatingNew = false; editingHub = hub }
            Button("Show in Finder") {
                hub.ensureFolderStructure()
                NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: hub.folder)
            }
            Divider()
            Button("Remove Hub", role: .destructive) { removingHub = hub }
        }
    }

    // MARK: - Tier 2: Hub Sidebar Column (Header, Agents, Spaces, Threads)

    private struct RowPair<Item: Identifiable>: Identifiable {
        let id: Item.ID
        let items: [Item]
    }

    private func chunkPairs<Item: Identifiable>(_ items: [Item], columns: Int = 2) -> [RowPair<Item>] {
        let step = max(1, columns)
        var rows: [RowPair<Item>] = []
        rows.reserveCapacity((items.count + step - 1) / step)
        var i = 0
        while i < items.count {
            let slice = Array(items[i..<min(i + step, items.count)])
            if let first = slice.first {
                rows.append(RowPair(id: first.id, items: slice))
            }
            i += step
        }
        return rows
    }

    private func hubColumn(_ hub: Hub, proxy: ScrollViewProxy) -> some View {
        let spokes = resolvedSpokes(for: hub)
        let agents = matchingAgents(for: hub, spokes: spokes)
        let threads = allHubThreads(for: hub, spokes: spokes).filter { !model.chatterboxFamilyIDs.contains($0.session.id) }
        let items = hubItems(threads, peerThreads(for: hub, spokes: spokes))
        let spaceCounts = Dictionary(grouping: items, by: \.sourceKey).mapValues(\.count)
        let spaceRows = spacesExpanded ? chunkPairs(spokes, columns: 2) : []

        let activeFilter = selectedSpaceFilter.flatMap { key in
            (key == "hub" || spokes.contains(where: { $0.id == key })) ? key : nil
        }
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let openSpoke = activeFilter.flatMap { key in spokes.first { $0.id == key } }
        // The open Space's main thread has its own section, above the others.
        let mainThread = query.isEmpty ? openSpoke?.projectFolder.flatMap { model.spaceMain(of: $0, peers: allPeers) } : nil
        let filtered = activeFilter.map { key in items.filter { $0.sourceKey == key && $0.id.chat != mainThread?.id } } ?? items
        let searched = query.isEmpty ? filtered : filtered.filter { item in
            switch item {
            case .local(let entry):
                entry.session.title.localizedCaseInsensitiveContains(query)
                    || entry.sourceName.localizedCaseInsensitiveContains(query)
                    || StudioSessionSummary.note(entry.session, limit: 120).localizedCaseInsensitiveContains(query)
            case .peer(let peer):
                peer.row.title.localizedCaseInsensitiveContains(query)
                    || peer.row.label.localizedCaseInsensitiveContains(query)
                    || (spokes.first { $0.id == peer.space }?.displayLabel.localizedCaseInsensitiveContains(query) ?? false)
            }
        }
        // Pins are each Mac's own: only this Mac's threads can be pinned here.
        let pinnedThreads = searched.filter { $0.session.map(model.isPinnedThread) ?? false }
        let unpinnedThreads = searched.filter { !($0.session.map(model.isPinnedThread) ?? false) }
        let pinnedRows = chunkPairs(pinnedThreads, columns: 2)
        let limit = 20
        let visible = showAllThreads ? unpinnedThreads : Array(unpinnedThreads.prefix(limit))
        let threadRows = chunkPairs(visible, columns: 2)
        let activeFilterSpoke: DisplaySpoke? = activeFilter.flatMap { key in
            spokes.first(where: { $0.id == key })
        }
        let activeFilterLabel: String? = activeFilter.flatMap { key in
            if key == "hub" { return "Hub" }
            return activeFilterSpoke?.displayLabel
        }
        let hubSubfolders = cachedHubSubfolders.folder == hub.folder ? cachedHubSubfolders.items : []

        return VStack(spacing: 0) {
            hubHeader(hub)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    agentsSection(hub: hub, agents: agents, threadSessions: threads.map(\.session))
                        .padding(.bottom, 6)
                    Divider().opacity(0.45).padding(.vertical, 2)

                    if !pinnedThreads.isEmpty {
                        HStack(spacing: 5) {
                            Image(systemName: "pin.fill")
                                .font(.caption2)
                                .foregroundStyle(.orange)
                            Text("Pinned")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Text("\(pinnedThreads.count)")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.tertiary)
                            Spacer()
                        }
                        .padding(.horizontal, 4)

                        ForEach(pinnedRows) { row in
                            HStack(alignment: .top, spacing: 8) {
                                ForEach(row.items) { item in
                                    hubItem(item, card: true, in: hub, hubSubfolders: hubSubfolders)
                                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                                }
                                ForEach(0..<(2 - row.items.count), id: \.self) { _ in
                                    Color.clear.frame(maxWidth: .infinity, maxHeight: 0)
                                }
                            }
                            .fixedSize(horizontal: false, vertical: true)
                            .environment(\.threadCardFills, true)
                        }

                        Divider().opacity(0.45).padding(.vertical, 6)
                    }

                    spacesHeader(hub, count: spokes.count)
                    if spacesExpanded {
                        if spokes.isEmpty {
                            Text(hub.kind == .tagBacked
                                 ? "No Spaces use this Playbook yet."
                                 : "No Spaces added yet.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 4)
                        } else if spacesAsPills {
                            FlowLayout(spacing: 6) {
                                ForEach(spokes) { spoke in
                                    spacePillItem(spoke, in: hub, count: spaceCounts[spoke.id] ?? 0)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 2)
                            .padding(.top, 2)
                        } else {
                            ForEach(spaceRows) { row in
                                HStack(alignment: .top, spacing: 8) {
                                    ForEach(row.items) { spoke in
                                        spaceCardItem(spoke, in: hub, count: spaceCounts[spoke.id] ?? 0)
                                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                                    }
                                    ForEach(0..<(2 - row.items.count), id: \.self) { _ in
                                        Color.clear.frame(maxWidth: .infinity, maxHeight: 0)
                                    }
                                }
                                .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }

                    Divider().opacity(0.45).padding(.vertical, 6)

                    if let openSpoke, query.isEmpty {
                        mainThreadSection(mainThread, of: openSpoke, items: filtered, in: hub, hubSubfolders: hubSubfolders)
                    }
                    threadsHeader(title: mainThread == nil ? "Threads" : "Other threads", count: unpinnedThreads.count, activeFilterLabel: activeFilterLabel, activeSpoke: activeFilterSpoke, in: hub)
                    if unpinnedThreads.isEmpty {
                        Text(query.isEmpty ? (pinnedThreads.isEmpty ? (mainThread == nil ? "No active threads yet." : "None.") : "All active threads are pinned above.") : "No matching threads.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 6)
                    } else if threadsAsCards {
                        ForEach(threadRows) { row in
                            HStack(alignment: .top, spacing: 8) {
                                ForEach(row.items) { item in
                                    hubItem(item, card: true, in: hub, hubSubfolders: hubSubfolders)
                                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                                }
                                ForEach(0..<(2 - row.items.count), id: \.self) { _ in
                                    Color.clear.frame(maxWidth: .infinity, maxHeight: 0)
                                }
                            }
                            .fixedSize(horizontal: false, vertical: true)
                            .environment(\.threadCardFills, true)
                        }
                        if unpinnedThreads.count > limit {
                            Button(showAllThreads ? "Show fewer" : "Show all \(unpinnedThreads.count)") {
                                showAllThreads.toggle()
                            }
                            .font(.caption)
                            .buttonStyle(.plain)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.top, 2)
                        }
                    } else {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(visible) { item in
                                hubItem(item, card: false, in: hub, hubSubfolders: hubSubfolders)
                            }
                        }
                        if unpinnedThreads.count > limit {
                            Button(showAllThreads ? "Show fewer" : "Show all \(unpinnedThreads.count)") {
                                showAllThreads.toggle()
                            }
                            .font(.caption)
                            .buttonStyle(.plain)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.top, 2)
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 10)
            }
        }
        .onChange(of: model.pendingSpaceMove, initial: true) { _, move in
            guard let move, move.hubID == hub.id, model.selectedHubID == hub.id else { return }
            model.pendingSpaceMove = nil
            guard model.selectedID == move.threadID else { return }
            clearSearch()
            selectedSpaceFilter = move.spaceID
            spacesExpanded = true
            // Scroll to the outer row in the lazy stack, including the second
            // card of a pair. Pinned threads always use the card layout.
            let pinned = threads.contains { $0.id == move.threadID && model.isPinnedThread($0.session) }
            let group = items.filter { $0.sourceKey == move.spaceID && ($0.session.map(model.isPinnedThread) ?? false) == pinned }
            guard let index = group.firstIndex(where: { $0.session?.id == move.threadID }) else { return }
            showAllThreads = !pinned && index >= limit
            let row = pinned || threadsAsCards ? group[index - index % 2].id : group[index].id
            DispatchQueue.main.async {
                guard model.selectedID == move.threadID, selectedSpaceFilter == move.spaceID else { return }
                proxy.scrollTo(row)
            }
        }
        .task(id: hub.folder) {
            await refreshSubfoldersCache(for: hub.folder)
        }
        .onAppear { if let opens, let spoke = spokes.first(where: { $0.id == opens }) { selectSpace(spoke, in: hub) } }
    }

    private func refreshSubfoldersCache(for folder: String) async {
        let items = await Task.detached(priority: .utility) {
            Studio.existingSubfolders(in: folder)
        }.value
        cachedHubSubfolders = (folder, items)
    }

    private func hubHeader(_ hub: Hub) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(hub.name)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Text(hub.kind == .tagBacked ? "Playbook" : "Hub")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(Capsule().fill(Color.primary.opacity(0.07)))
                Spacer()
                Button {
                    model.askNewChat(in: hub)
                } label: {
                    Image(systemName: "plus")
                        .font(.callout)
                }
                .buttonStyle(.borderless)
                .help("New Hub Thread")
                .accessibilityLabel("New Hub Thread")

                Menu {
                    Button("Edit CONTEXT.md") {
                        openHubContext(hub)
                    }
                    if hub.kind == .vertical {
                        Button("Open brand/") {
                            hub.ensureFolderStructure()
                            NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: hub.brandDirectory)
                        }
                    }
                    Button("Tools\u{2026}") { toolsHub = hub }
                    Button("Edit Hub\u{2026}") { isCreatingNew = false; editingHub = hub }
                    Button("Reveal in Finder") {
                        hub.ensureFolderStructure()
                        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: hub.folder)
                    }
                    Divider()
                    Button("Remove Hub", role: .destructive) { removingHub = hub }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Hub actions")
            }

            HStack(spacing: 6) {
                compactPillButton(icon: "doc.text", label: "CONTEXT.md") {
                    openHubContext(hub)
                }
                if hub.kind == .vertical {
                    compactPillButton(icon: "paintpalette", label: "brand/") {
                        hub.ensureFolderStructure()
                        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: hub.brandDirectory)
                    }
                }
                compactPillButton(icon: "wrench.and.screwdriver", label: "Tools") {
                    toolsHub = hub
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    private func compactPillButton(icon: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon).font(.caption2)
                Text(label).font(.caption2)
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(0.06)))
        }
        .buttonStyle(.plain)
    }

    // MARK: - Agents Section (matches ActivitySidebar Agents circles)

    private func agentsSection(hub: Hub, agents: [Companion.Agent], threadSessions: [ChatSession]) -> some View {
        let grid = ActivitySidebar.agentGrid(width: max(0, agentsWidth - 3))
        let columns = Array(repeating: GridItem(.fixed(grid.cell), spacing: 10, alignment: .topLeading), count: grid.columns)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Text(agents.count == 1 ? "Agent" : "Agents")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityAddTraits(.isHeader)
                if !agents.isEmpty {
                    Text("\(agents.count)")
                        .font(.caption2.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
                Spacer(minLength: 4)
                if let primaryAgent = agents.first {
                    Button {
                        viewingAgentMemory = primaryAgent
                    } label: {
                        Image(systemName: "brain")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                    .help("Open \(primaryAgent.name)'s memory (agent/)")

                    Button {
                        editingAgent = primaryAgent
                    } label: {
                        Image(systemName: "slider.horizontal.3")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                    .help("Edit \(primaryAgent.name) settings")
                } else {
                    Button {
                        creatingAgentForHub = hub
                    } label: {
                        Image(systemName: "plus")
                            .font(.caption)
                    }
                    .buttonStyle(.borderless)
                    .help("Add Hub Agent for \(hub.name)")
                }
            }
            .padding(.horizontal, 4)

            if agents.isEmpty {
                Button {
                    creatingAgentForHub = hub
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "person.badge.plus")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text("Add Hub Agent\u{2026}")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.09), lineWidth: 1))
                    .contentShape(RoundedRectangle(cornerRadius: 10))
                }
                .buttonStyle(.plain)
            } else if agents.count == 1, let singleAgent = agents.first {
                HStack(alignment: .center, spacing: 10) {
                    agentCircle(singleAgent, hub: hub, size: 64)
                    HubAgentSpeechBubble(
                        agent: singleAgent,
                        hub: hub,
                        session: model.session(id: singleAgent.sessionID),
                        threadSessions: threadSessions,
                        agentModel: agentModel
                    ) {
                        openAgent(singleAgent)
                    }
                }
                .padding(.horizontal, 4)
            } else {
                LazyVGrid(columns: columns, alignment: .leading, spacing: 12) {
                    ForEach(agents) { agent in
                        agentCircle(agent, hub: hub, size: grid.cell)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
                    let rounded = width.rounded()
                    if abs(agentsWidth - rounded) >= 1 { agentsWidth = rounded }
                }
                .padding(.horizontal, 4)
            }
        }
    }

    private func openAgent(_ agent: Companion.Agent) {
        if let session = model.session(id: agent.sessionID) {
            Attention.shared.markSeen(session.id)
            model.selectedID = session.id
        } else {
            agentModel.open(agent.sessionID, in: model)
        }
    }

    private func agentCircle(_ agent: Companion.Agent, hub: Hub, size: CGFloat) -> some View {
        let avatar = max(32, size - 8)
        let session = model.session(id: agent.sessionID)
        let selected = model.selectedID == agent.sessionID
        let modelColor = session.map { readerStyle.color(for: $0) } ?? Color.accentColor
        let running = session?.isRunning == true || agent.isRunning == true || agentModel.runningAgents.contains(agent.id)
        let waiting = session?.isWaitingOnYou == true
        let unread = Attention.shared.unread.contains(agent.sessionID)
        let hasQueued = !(session?.queuedItems.isEmpty ?? true)
        let modelLabel = session?.record.provider.label ?? session?.record.backend.label ?? ""
        let helpParts = [
            agent.name,
            (!agent.displayScopeLabel.isEmpty && agent.displayScopeLabel.caseInsensitiveCompare(agent.name) != .orderedSame) ? agent.displayScopeLabel : nil,
            modelLabel.isEmpty ? nil : modelLabel
        ].compactMap { $0 }

        return Button {
            if let session {
                model.selectedID = session.id
                Attention.shared.markSeen(session.id)
            } else {
                agentModel.open(agent.sessionID, in: model)
            }
        } label: {
            ZStack(alignment: .bottomTrailing) {
                AgentAvatar(agent: agent, size: avatar)
                    .padding(3.5)
                    .background(
                        Circle()
                            .fill(selected ? modelColor.opacity(0.16) : Color.clear)
                    )
                    .overlay(
                        Circle()
                            .strokeBorder(modelColor.opacity(selected ? 1.0 : 0.85), lineWidth: selected ? 3 : 2.25)
                    )
                    .contentShape(Circle())

                if waiting {
                    Circle()
                        .fill(Color.attention)
                        .frame(width: 15, height: 15)
                        .overlay {
                            Image(systemName: "exclamationmark")
                                .font(.system(size: 8.5, weight: .bold))
                                .foregroundStyle(.white)
                        }
                        .overlay(Circle().stroke(Color(nsColor: .windowBackgroundColor), lineWidth: 2))
                } else if running {
                    Circle()
                        .fill(Color(nsColor: .controlBackgroundColor))
                        .frame(width: 16, height: 16)
                        .overlay {
                            ActivitySpinner(color: modelColor)
                                .frame(width: 10, height: 10)
                        }
                        .overlay(Circle().stroke(Color(nsColor: .windowBackgroundColor), lineWidth: 1.5))
                } else if unread {
                    Circle()
                        .fill(Color.blue)
                        .frame(width: 11, height: 11)
                        .overlay(Circle().stroke(Color(nsColor: .windowBackgroundColor), lineWidth: 2))
                } else if hasQueued {
                    Circle()
                        .fill(readerStyle.queuedColor)
                        .frame(width: 11, height: 11)
                        .overlay(Circle().stroke(Color(nsColor: .windowBackgroundColor), lineWidth: 2))
                }
            }
        }
        .buttonStyle(.plain)
        .help(helpParts.joined(separator: " \u{00B7} "))
        .accessibilityLabel(helpParts.joined(separator: ", "))
        .contextMenu {
            if unread {
                Button { Attention.shared.markSeen(agent.sessionID) } label: {
                    Label("Mark as Read", systemImage: "checkmark.circle")
                }
            }
            Button { viewingAgentMemory = agent } label: {
                Label("Memory (agent/)\u{2026}", systemImage: "brain")
            }
            Button {
                let mem = AgentMemory.forAgent(agent.id)
                mem.ensure(agentName: agent.name, scopeLabel: agent.scopeLabel)
                editingMarkdownFile = EditableMarkdownFile(
                    title: "\(agent.name) · instructions.md",
                    subtitle: "Agent instructions",
                    path: mem.directory.appendingPathComponent("instructions.md").path
                )
            } label: {
                Label("Edit instructions.md", systemImage: "doc.text")
            }
            Button { editingAgent = agent } label: {
                Label("Agent Settings\u{2026}", systemImage: "slider.horizontal.3")
            }
            Divider()
            Button("Check Now") { Task { await agentModel.runAgent(agent.id) } }
                .disabled(running)
            if let session {
                Divider()
                menu(session)
            }
        }
    }

    // MARK: - Spaces Section (2-column cards matching ThreadCard design)

    private struct DisplaySpoke: Identifiable {
        var id: String
        var rawSpoke: HubSpoke?
        var kind: HubSpoke.Kind
        var name: String
        var defaultName: String
        var displayLabel: String
        var role: String?
        var tags: [String]
        var studio: Studio?
        var projectFolder: String?
        var projectSession: ChatSession?
    }

    private func spacesHeader(_ hub: Hub, count: Int) -> some View {
        HStack(spacing: 6) {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) { spacesExpanded.toggle() }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: spacesExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 10)
                    Text("Spaces")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityAddTraits(.isHeader)
                    Text("\(count)")
                        .font(.caption2.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
            }
            .buttonStyle(.plain)
            Spacer(minLength: 4)
            if spacesExpanded, count > 0 {
                MonochromeIconToggle(
                    selection: $spacesAsPills,
                    options: [
                        .init(value: true, icon: "capsule", label: "Compact Space pills", help: "Show Spaces as compact filter pills"),
                        .init(value: false, icon: "square.grid.2x2", label: "Full Space cards", help: "Show Spaces as full cards"),
                    ],
                    compact: true
                )
            }
            if hub.kind == .vertical {
                Button { linkingHub = hub } label: {
                    Image(systemName: "plus").font(.caption)
                }
                .buttonStyle(.borderless)
                .help("Add Space")
                .accessibilityLabel("Add Space")
            }
        }
        .padding(.horizontal, 4)
    }

    private func spaceCardItem(_ spoke: DisplaySpoke, in hub: Hub, count: Int) -> some View {
        let kitLabel = spoke.tags.first.map { tagRegistry.tag(for: $0)?.name ?? $0 }
        let iconKey = SpaceIcons.key(studioID: spoke.studio?.id, projectFolder: spoke.projectFolder)
        let iconFolder = spoke.projectFolder ?? spoke.studio?.folder
        return HubSpaceCard(
            name: spoke.name,
            kind: spoke.kind,
            role: spoke.role,
            kitLabel: kitLabel,
            iconKey: iconKey,
            iconFolder: iconFolder,
            threadCount: count,
            selected: selectedSpaceFilter == spoke.id,
            onSelect: {
                selectSpace(spoke, in: hub)
            },
            onOpenContext: { openSpaceContext(spoke, in: hub) },
            onNewThread: { startThreadInSpoke(spoke, in: hub) }
        )
        .contextMenu { spaceContextMenu(spoke, in: hub, iconKey: iconKey, iconFolder: iconFolder) }
    }

    private func spacePillItem(_ spoke: DisplaySpoke, in hub: Hub, count: Int) -> some View {
        let iconKey = SpaceIcons.key(studioID: spoke.studio?.id, projectFolder: spoke.projectFolder)
        let iconFolder = spoke.projectFolder ?? spoke.studio?.folder
        return HubSpacePill(
            name: spoke.name,
            kind: spoke.kind,
            iconKey: iconKey,
            iconFolder: iconFolder,
            threadCount: count,
            selected: selectedSpaceFilter == spoke.id,
            onSelect: {
                selectSpace(spoke, in: hub)
            }
        )
        .contextMenu { spaceContextMenu(spoke, in: hub, iconKey: iconKey, iconFolder: iconFolder) }
    }

    @ViewBuilder
    private func spaceContextMenu(_ spoke: DisplaySpoke, in hub: Hub, iconKey: String, iconFolder: String?) -> some View {
        let assignedSet = Set(spoke.tags)
        Button("New Thread in \(spoke.name)") { startThreadInSpoke(spoke, in: hub) }
        Button("Edit CONTEXT.md") { openSpaceContext(spoke, in: hub) }
        if let folder = spoke.projectFolder, !tagRegistry.activeTags.isEmpty {
            Menu("Playbooks") {
                ForEach(tagRegistry.activeTags) { tag in
                    let assigned = assignedSet.contains(tag.id)
                    Button {
                        togglePlaybook(tag.id, forProjectFolder: folder)
                    } label: {
                        if assigned {
                            Label(tag.name, systemImage: "checkmark")
                        } else {
                            Text(tag.name)
                        }
                    }
                }
            }
        }
        Button("Rename Space\u{2026}") {
            renamingSpace = RenameSpaceTarget(
                hubID: hub.id,
                isVerticalHub: hub.kind == .vertical,
                rawSpokeID: spoke.rawSpoke?.id,
                iconKey: iconKey,
                currentName: spoke.name,
                defaultName: spoke.defaultName,
                currentRole: spoke.role ?? ""
            )
        }
        Button("Change Icon\u{2026}") {
            pickingIconFor = SpaceIconTarget(
                name: spoke.name,
                kind: spoke.kind,
                iconKey: iconKey,
                iconFolder: iconFolder
            )
        }
        Button("Open \(spoke.kind == .studio ? "Studio" : (hub.kind == .vertical ? "Space" : "Project"))") { openSpoke(spoke, in: hub) }
        if hub.kind == .vertical, let raw = spoke.rawSpoke {
            Divider()
            Button("Remove from Hub", role: .destructive) { removeSpoke(raw, from: hub.id) }
        }
    }

    // MARK: - Main thread (SpaceMain, plans/space-main-thread.md)

    /// Choosing a Space shows it and opens its main thread; choosing it again goes back to the
    /// whole Hub and leaves the open chat alone.
    private func selectSpace(_ spoke: DisplaySpoke, in hub: Hub) {
        showAllThreads = false
        guard selectedSpaceFilter != spoke.id else { selectedSpaceFilter = nil; return }
        selectedSpaceFilter = spoke.id
        guard let folder = spoke.projectFolder else { return }
        let peers = PeerHubThreads.entries(allPeers, in: hub, spaces: [(spoke.id, folder)]).contains { $0.space == spoke.id }
        let hasThreads = peers || threadEntries(for: hub, spokes: resolvedSpokes(for: hub)).contains { $0.sourceKey == spoke.id }
        switch model.opening(folder, hasThreads: hasThreads, peers: allPeers) {
        case .main(let id):
            Attention.shared.markSeen(id)
            model.selectedID = id
        case .otherMac(let id):
            // Away: its last-known card shows, marked offline, and the open chat stays.
            let client = StudioClient.shared
            guard client.directoryError == nil else { return }
            client.openFromDirectory(id)
            if client.active { model.selectedID = nil }
        case .new:
            guard let owner = hub.kind == .vertical ? hub : owningVerticalHub(forProjectFolder: folder) else { return }
            model.newMainChat(in: owner, folder: folder, name: spoke.name)
        case .choose, .list: break
        }
    }

    @ViewBuilder
    private func mainThreadSection(_ main: AppModel.SpaceMainThread?, of spoke: DisplaySpoke, items: [HubItem], in hub: Hub,
                                   hubSubfolders: [(name: String, path: String)]) -> some View {
        if let main {
            VStack(alignment: .leading, spacing: 8) {
                Text("Main thread")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.horizontal, 4)
                switch main {
                case .here(let session):
                    threadCardItem(HubThreadEntry(session: session, sourceKey: spoke.id, sourceName: spoke.displayLabel, sourceIcon: "folder"),
                                   in: hub, hubSubfolders: hubSubfolders)
                    let latest = StudioSessionSummary.note(session, limit: 140)
                    if !latest.isEmpty {
                        Text(latest).font(.caption).foregroundStyle(.secondary).lineLimit(2).padding(.horizontal, 6)
                    }
                    if session.record.mainSince != nil, let folder = spoke.projectFolder {
                        HStack(spacing: 6) {
                            compactPillButton(icon: "list.bullet.clipboard", label: SpaceStatus.fileName) {
                                SpaceStatus.ensure(in: RuntimePaths.normalize(folder), name: spoke.name)
                                editingMarkdownFile = EditableMarkdownFile(title: "\(spoke.name) \u{00B7} \(SpaceStatus.fileName)",
                                                                           subtitle: "Where the work stands. The main thread keeps it current.",
                                                                           path: SpaceStatus.file(in: folder))
                            }
                            if session.record.freshStart == nil {
                                compactPillButton(icon: "arrow.counterclockwise", label: "Start Fresh\u{2026}") { model.startingFresh = session }
                                    .disabled(session.isRunning)
                            }
                        }
                        .padding(.horizontal, 4)
                        FreshStartNotice(session: session).clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                case .otherMac(let row):
                    PeerChatCell(row: row, card: true)
                    if StudioClient.shared.directoryError != nil {
                        Text("On \(ComputerNames.shared.displayName(for: row.label, fallback: row.label)), which is offline. This is how it last looked.")
                            .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 6)
                    }
                }
            }
            .padding(.bottom, 10)
        } else if spoke.projectFolder.map({ SpaceMain.space(containing: $0, hubs: model.activeHubs) != nil }) == true, !items.isEmpty {
            chooseMainRow(items, of: spoke).padding(.bottom, 10)
        }
    }

    /// Threads, none of them main: suggests the most recent. Nothing is chosen on its own.
    private func chooseMainRow(_ items: [HubItem], of spoke: DisplaySpoke) -> some View {
        let candidates = items.compactMap(\.session).filter(model.canBeMain).sorted { $0.lastActivity > $1.lastActivity }
        return VStack(alignment: .leading, spacing: 6) {
            Text("Choose a main thread").font(.callout.weight(.semibold))
            if let suggested = candidates.first {
                Text("Opening \(spoke.name) will go to it. Suggested: \u{201C}\(suggested.title)\u{201D}, the most recent.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Button("Use It") { model.setMain(suggested, true); model.selectedID = suggested.id }
                        .accessibilityLabel("Make \(suggested.title) the main thread")
                    if candidates.count > 1 {
                        Menu("Another\u{2026}") {
                            ForEach(candidates.dropFirst()) { session in
                                Button(session.title) { model.setMain(session, true); model.selectedID = session.id }
                            }
                        }
                        .fixedSize()
                    }
                }
                .controlSize(.small)
            } else {
                Text("Its threads are on the other Mac. Choose one there, or on your iPhone: right-click or hold a thread, then Make Main Thread.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.16), style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("choose-main-thread")
    }

    // MARK: - Threads Section (reuses ThreadCard matching Activity/Projects/Studios)

    private struct HubThreadEntry: Identifiable {
        var id: UUID { session.id }
        var session: ChatSession
        var sourceKey: String
        var sourceName: String
        var sourceIcon: String
    }

    /// A row in the Hub: this Mac's thread, or the other Mac's. Both Macs can have the same chat ID.
    private enum HubItem: Identifiable {
        case local(HubThreadEntry)
        case peer(PeerHubThreads.Entry)

        var id: ThreadListing.ID {
            switch self {
            case .local(let entry): .init(computer: Flavor.localComputer, chat: entry.id)
            case .peer(let peer): peer.id
            }
        }
        var sourceKey: String {
            switch self {
            case .local(let entry): entry.sourceKey
            case .peer(let peer): peer.space
            }
        }
        var session: ChatSession? {
            if case .local(let entry) = self { return entry.session }
            return nil
        }
    }

    private func peerThreads(for hub: Hub, spokes: [DisplaySpoke]) -> [PeerHubThreads.Entry] {
        let directory = peerDirectory
        guard !directory.isEmpty else { return [] }
        return PeerHubThreads.entries(directory, in: hub, spaces: spokes.compactMap { spoke in
            spoke.projectFolder.map { (spoke.id, $0) }
        })
    }

    /// For the rail's badge. Works out the Hub's Spaces only when something there is waiting.
    private func peersWaiting(in hub: Hub) -> Int {
        guard peerDirectory.contains(where: \.waiting) else { return 0 }
        return peerThreads(for: hub, spokes: resolvedSpokes(for: hub)).count { $0.row.waiting }
    }

    /// Both Macs' threads in one order: needs you, working, unread, then newest.
    private func hubItems(_ local: [HubThreadEntry], _ peers: [PeerHubThreads.Entry]) -> [HubItem] {
        guard !peers.isEmpty else { return local.map(HubItem.local) }
        let ranked = local.map { (HubItem.local($0), statusRank(for: $0.session), $0.session.lastActivity) }
            + peers.map { (HubItem.peer($0), $0.row.waiting ? 0 : $0.row.running ? 1 : 3, $0.row.date) }
        return ranked.sorted { $0.1 != $1.1 ? $0.1 < $1.1 : $0.2 > $1.2 }.map(\.0)
    }

    @ViewBuilder
    private func hubItem(_ item: HubItem, card: Bool, in hub: Hub, hubSubfolders: [(name: String, path: String)]) -> some View {
        switch item {
        case .local(let entry):
            if card { threadCardItem(entry, in: hub, hubSubfolders: hubSubfolders) }
            else { threadListItem(entry, in: hub, hubSubfolders: hubSubfolders) }
        case .peer(let peer): PeerChatCell(row: peer.row, card: card)
        }
    }

    private func threadsHeader(title: String, count: Int, activeFilterLabel: String?, activeSpoke: DisplaySpoke?, in hub: Hub) -> some View {
        HStack(spacing: 6) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
                .accessibilityAddTraits(.isHeader)
            Text("\(count)")
                .font(.caption2.weight(.semibold).monospacedDigit())
                .foregroundStyle(.tertiary)
            if let label = activeFilterLabel {
                Button {
                    selectedSpaceFilter = nil
                    showAllThreads = false
                } label: {
                    HStack(spacing: 3) {
                        Text(label)
                        Image(systemName: "xmark").font(.system(size: 8, weight: .bold))
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(Capsule().fill(Color.primary.opacity(0.08)))
                }
                .buttonStyle(.plain)
                .help("Show threads from all Spaces")
            }
            Spacer(minLength: 4)
            if let spoke = activeSpoke {
                Button { openSpaceContext(spoke, in: hub) } label: {
                    Image(systemName: "doc.text").font(.caption)
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help("Edit \(spoke.name) CONTEXT.md")

                Button { startThreadInSpoke(spoke, in: hub) } label: {
                    Image(systemName: "plus").font(.caption)
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help("New thread in \(spoke.name)")
            }
            ListCardsToggle(cards: $threadsAsCards, compact: true)
                .help("Show Hub threads as list or cards")
        }
        .padding(.horizontal, 4)
    }

    private func threadListItem(_ entry: HubThreadEntry, in hub: Hub, hubSubfolders: [(name: String, path: String)]) -> some View {
        let session = entry.session
        let selected = model.selectedID == session.id
        return HStack(spacing: 6) {
            SidebarRow(session: session, shortcut: nil)
            Button { openThreadContext(entry, in: hub) } label: {
                Image(systemName: "doc.text")
                    .font(.caption2)
                    .foregroundStyle(session.record.threadFolder != nil ? Color.secondary : Color.secondary.opacity(0.45))
            }
            .buttonStyle(.plain)
            .help(session.record.threadFolder != nil ? "Edit thread CONTEXT.md" : "Create thread folder & CONTEXT.md")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(selected ? SessionMarks.selectedFill : Color.clear)
                .needsYouBar(session.isWaitingOnYou)
        )
        .contentShape(Rectangle())
        .onTapGesture {
            Attention.shared.markSeen(session.id)
            model.selectedID = session.id
        }
        .contextMenu {
            threadContextMenu(entry, in: hub, hubSubfolders: hubSubfolders)
        }
    }

    private func threadCardItem(
        _ entry: HubThreadEntry,
        in hub: Hub,
        hubSubfolders: [(name: String, path: String)]
    ) -> some View {
        ThreadCard(
            session: entry.session,
            expanded: false,
            iconOnly: false,
            selected: model.selectedID == entry.session.id,
            showsThumbnail: false,
            onOpenContext: { openThreadContext(entry, in: hub) }
        ) {
            model.selectedID = entry.session.id
            Attention.shared.markSeen(entry.session.id)
        }
        .contextMenu {
            threadContextMenu(entry, in: hub, hubSubfolders: hubSubfolders)
        }
    }

    @ViewBuilder
    private func threadContextMenu(
        _ entry: HubThreadEntry,
        in hub: Hub,
        hubSubfolders: [(name: String, path: String)]
    ) -> some View {
        if let folder = entry.session.record.threadFolder,
           let folderName = entry.session.record.threadFolderName {
            Button("Edit CONTEXT.md") {
                let parentName = model.studio(for: entry.session)?.name ?? entry.sourceName
                let ctx = Studio.ensureThreadFolder(at: folder, name: entry.session.title, parentName: parentName)
                editingMarkdownFile = EditableMarkdownFile(
                    title: "\(folderName) · CONTEXT.md",
                    subtitle: "Thread folder in \(parentName)",
                    path: ctx
                )
            }
            Button("Show Folder in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: folder)])
            }
            Divider()
        } else if (model.studio(for: entry.session) != nil || entry.session.record.hubID != nil), !entry.session.isRunning {
            let studio = model.studio(for: entry.session)
            let parentName = studio?.name ?? hub.name
            let existing = studio == nil ? hubSubfolders : []
            Button("Edit CONTEXT.md (Create Folder)") {
                if let ctx = model.createThreadFolder(for: entry.session) {
                    Task { await refreshSubfoldersCache(for: hub.folder) }
                    editingMarkdownFile = EditableMarkdownFile(
                        title: "\(entry.session.record.threadFolderName ?? entry.session.title) · CONTEXT.md",
                        subtitle: "Thread folder in \(parentName)",
                        path: ctx
                    )
                }
            }
            if !existing.isEmpty {
                Menu("Attach Existing Folder") {
                    ForEach(existing, id: \.path) { item in
                        Button(item.name) {
                            if let ctx = model.attachThreadFolder(for: entry.session, folder: item.path) {
                                editingMarkdownFile = EditableMarkdownFile(
                                    title: "\(item.name) · CONTEXT.md",
                                    subtitle: "Thread folder in \(parentName)",
                                    path: ctx
                                )
                            }
                        }
                    }
                }
            }
            Divider()
        }
        menu(entry.session)
    }

    private var emptyColumn: some View {
        VStack(spacing: 10) {
            Image(systemName: "atom")
                .font(.title2)
                .foregroundStyle(.secondary)
            Text("No Hubs Yet")
                .font(.callout.weight(.semibold))
            Text("Group Projects and Studios as Spaces under one Hub without moving repos.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 16)
            HStack(spacing: 8) {
                Button("Scan") { scanAndImportHubs() }
                    .controlSize(.small)
                Button("New Hub\u{2026}") {
                    isCreatingNew = true
                    editingHub = Hub(name: "", kind: .vertical, folder: "")
                }
                .controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Helpers

    private func projectCatalog() -> [(name: String, folder: String, session: ChatSession?)] {
        var byNorm: [String: (String, String, ChatSession?)] = [:]
        for (norm, session) in model.sidebarProjectsByNormalizedFolder {
            byNorm[norm] = (session.projectName, norm, session)
        }
        for folder in tagRegistry.projectTags.keys {
            let norm = RuntimePaths.normalize(folder)
            if byNorm[norm] == nil {
                byNorm[norm] = (URL(fileURLWithPath: norm).lastPathComponent, norm, nil)
            }
        }
        return byNorm.values.sorted { $0.0.localizedCaseInsensitiveCompare($1.0) == .orderedAscending }
    }

    /// Standalone Projects eligible to link into a Hub (excludes Spaces already owned by any vertical Hub).
    private func linkableStandaloneProjects() -> [(name: String, folder: String, session: ChatSession?)] {
        let hubsRoot = RuntimePaths.normalize(RuntimePaths.hubsDirectory.path)
        var ownedFolders = Set<String>()
        for hub in verticalHubs {
            for spoke in hub.spokes where spoke.kind == .project {
                ownedFolders.insert(spoke.normalizedTarget)
            }
        }
        var byNorm: [String: (String, String, ChatSession?)] = [:]
        for session in model.sidebarProjects {
            guard let folder = session.record.projectFolder else { continue }
            let norm = RuntimePaths.normalize(folder)
            if ownedFolders.contains(norm) || norm.hasPrefix(hubsRoot + "/") { continue }
            byNorm[norm] = (session.projectName, norm, session)
        }
        return byNorm.values.sorted { $0.0.localizedCaseInsensitiveCompare($1.0) == .orderedAscending }
    }

    private func matchingAgents(for hub: Hub, spokes: [DisplaySpoke]) -> [Companion.Agent] {
        let studioIDs = Set(spokes.compactMap { $0.studio?.id.uuidString.uppercased() })
        let projectPaths = Set(spokes.compactMap { $0.projectFolder.map(RuntimePaths.normalize) })
        let hubIDString = hub.id.uuidString.uppercased()
        return agentModel.agents.filter { agent in
            agent.effectiveScopes.contains { scope in
                if scope.kind == "hub", let sid = scope.scopeID, sid.uppercased() == hubIDString { return true }
                if scope.kind == "studio", let sid = scope.scopeID, studioIDs.contains(sid.uppercased()) { return true }
                if scope.kind == "project", let path = scope.scopeID, !path.isEmpty, projectPaths.contains(RuntimePaths.normalize(path)) { return true }
                return false
            }
        }
    }

    private func resolvedSpokes(for hub: Hub) -> [DisplaySpoke] {
        let projectsByFolder = model.sidebarProjectsByNormalizedFolder
        let rawList: [DisplaySpoke]
        switch hub.kind {
        case .vertical:
            rawList = hub.spokes.map { spoke in
                switch spoke.kind {
                case .studio:
                    let id = UUID(uuidString: spoke.target)
                    let studio = id.flatMap { model.studio($0) }
                    let defaultName = studio?.name ?? "Studio \(spoke.target.prefix(8))"
                    let iconKey = SpaceIcons.key(studioID: studio?.id, projectFolder: nil)
                    let name = spoke.trimmedLabel ?? SpaceIcons.shared.name(forKey: iconKey) ?? defaultName
                    let tags = (studio?.tags ?? []).map(ContextTag.normalizeSlug).sorted()
                    return DisplaySpoke(id: spoke.id, rawSpoke: spoke, kind: .studio, name: name, defaultName: defaultName, displayLabel: name, role: spoke.role, tags: tags, studio: studio, projectFolder: nil, projectSession: nil)
                case .project:
                    let norm = spoke.normalizedTarget
                    let session = projectsByFolder[norm]
                    let defaultName = session?.projectName ?? URL(fileURLWithPath: norm).lastPathComponent
                    let iconKey = SpaceIcons.key(studioID: nil, projectFolder: norm)
                    let name = spoke.trimmedLabel ?? SpaceIcons.shared.name(forKey: iconKey) ?? defaultName
                    let tags = tagRegistry.slugs(forProject: norm)
                    return DisplaySpoke(id: spoke.id, rawSpoke: spoke, kind: .project, name: name, defaultName: defaultName, displayLabel: name, role: spoke.role, tags: tags, studio: nil, projectFolder: norm, projectSession: session)
                }
            }
        case .tagBacked:
            guard let slug = hub.tagSlug else { return [] }
            let projects = projectCatalog()
            var list: [DisplaySpoke] = []
            for studio in model.activeStudios where (studio.tags ?? []).contains(where: { ContextTag.normalizeSlug($0) == slug }) {
                let iconKey = SpaceIcons.key(studioID: studio.id, projectFolder: nil)
                let name = SpaceIcons.shared.name(forKey: iconKey) ?? studio.name
                list.append(DisplaySpoke(
                    id: "studio:\(studio.id.uuidString)",
                    rawSpoke: nil,
                    kind: .studio,
                    name: name,
                    defaultName: studio.name,
                    displayLabel: name,
                    role: "Studio",
                    tags: (studio.tags ?? []).map(ContextTag.normalizeSlug).sorted(),
                    studio: studio,
                    projectFolder: nil,
                    projectSession: nil
                ))
            }
            for project in projects where tagRegistry.slugs(forProject: project.folder).contains(slug) {
                let iconKey = SpaceIcons.key(studioID: nil, projectFolder: project.folder)
                let name = SpaceIcons.shared.name(forKey: iconKey) ?? project.name
                list.append(DisplaySpoke(
                    id: "project:\(project.folder)",
                    rawSpoke: nil,
                    kind: .project,
                    name: name,
                    defaultName: project.name,
                    displayLabel: name,
                    role: "Project",
                    tags: tagRegistry.slugs(forProject: project.folder),
                    studio: nil,
                    projectFolder: project.folder,
                    projectSession: project.session
                ))
            }
            rawList = list
        }

        let nameCounts = Dictionary(grouping: rawList, by: { $0.name.lowercased() }).mapValues(\.count)
        return rawList.map { spoke in
            var copy = spoke
            if (nameCounts[spoke.name.lowercased()] ?? 0) > 1 {
                let suffix = spoke.kind == .studio ? "Studio" : "Project"
                copy.displayLabel = "\(spoke.name) (\(suffix))"
            }
            return copy
        }
    }

    private func statusRank(for session: ChatSession) -> Int {
        if session.isWaitingOnYou { return 0 }
        if session.isRunning || session.hasBackgroundWork { return 1 }
        if Attention.shared.unread.contains(session.id) { return 2 }
        return 3
    }

    private func allHubThreads(for hub: Hub, spokes: [DisplaySpoke]) -> [HubThreadEntry] {
        showsLocal ? threadEntries(for: hub, spokes: spokes) : []
    }

    private func threadEntries(for hub: Hub, spokes: [DisplaySpoke]) -> [HubThreadEntry] {
        var seen = Set<UUID>()
        var entries: [HubThreadEntry] = []

        let agentSessionIDs = Set(agentModel.agents.map(\.sessionID))
        func appendSession(_ session: ChatSession, key: String, name: String, icon: String) {
            guard session.record.archivedAt == nil,
                  session.record.agentID == nil,
                  !agentSessionIDs.contains(session.id),
                  !model.showsInsideParentCard(session),
                  session.record.sidequestOf == nil,
                  session.record.automationID == nil,
                  seen.insert(session.id).inserted else { return }
            entries.append(HubThreadEntry(
                session: session,
                sourceKey: key,
                sourceName: name,
                sourceIcon: icon
            ))
        }

        let projectSpokes: [(spoke: DisplaySpoke, norm: String)] = spokes.compactMap { spoke in
            guard let folder = spoke.projectFolder else { return nil }
            return (spoke, RuntimePaths.normalize(folder))
        }

        for session in model.indexedHubSessions(in: hub) {
            if let work = session.record.threadFolder {
                let normWork = RuntimePaths.normalize(work)
                if let match = projectSpokes.first(where: { $0.norm == normWork })
                    ?? projectSpokes.first(where: { normWork.hasPrefix($0.norm + "/") }) {
                    appendSession(session, key: match.spoke.id, name: match.spoke.displayLabel, icon: "folder")
                    continue
                }
            }
            appendSession(session, key: "hub", name: "Hub", icon: "atom")
        }

        for spoke in spokes {
            if let studio = spoke.studio {
                for session in model.indexedStudioSessions(in: studio) {
                    appendSession(session, key: spoke.id, name: spoke.displayLabel, icon: "paintpalette")
                }
            } else if let folder = spoke.projectFolder {
                let norm = RuntimePaths.normalize(folder)
                if let main = spoke.projectSession {
                    appendSession(main, key: spoke.id, name: spoke.displayLabel, icon: "folder")
                    for child in model.sidechats(of: main) {
                        appendSession(child, key: spoke.id, name: spoke.displayLabel, icon: "folder")
                    }
                    for wt in model.worktrees(of: main) {
                        appendSession(wt, key: spoke.id, name: spoke.displayLabel, icon: "folder")
                        for child in model.sidechats(of: wt) {
                            appendSession(child, key: spoke.id, name: spoke.displayLabel, icon: "folder")
                        }
                    }
                }
                for session in model.nonStudioSessions(underNormalizedFolder: norm) {
                    appendSession(session, key: spoke.id, name: spoke.displayLabel, icon: "folder")
                }
            }
        }

        return entries.sorted { a, b in
            let ra = statusRank(for: a.session), rb = statusRank(for: b.session)
            if ra != rb { return ra < rb }
            return a.session.lastActivity > b.session.lastActivity
        }
    }

    private func openThreadContext(_ entry: HubThreadEntry, in hub: Hub) {
        let session = entry.session
        if let folder = session.record.threadFolder, let name = session.record.threadFolderName {
            let parentName = model.studio(for: session)?.name ?? hub.name
            let ctx = Studio.ensureThreadFolder(at: folder, name: session.title, parentName: parentName)
            editingMarkdownFile = EditableMarkdownFile(
                title: "\(name) · CONTEXT.md",
                subtitle: "Thread folder in \(parentName)",
                path: ctx
            )
            return
        }
        if let folder = session.record.projectFolder {
            let fm = FileManager.default
            for candidate in ["CONTEXT.md", "AGENTS.md", "CLAUDE.md"] {
                let path = (folder as NSString).appendingPathComponent(candidate)
                if fm.fileExists(atPath: path) {
                    editingMarkdownFile = EditableMarkdownFile(
                        title: "\(session.projectName) · \(candidate)",
                        subtitle: "Project guide",
                        path: path
                    )
                    return
                }
            }
            let ctx = Studio.ensureThreadFolder(at: folder, name: session.projectName, parentName: hub.name)
            editingMarkdownFile = EditableMarkdownFile(
                title: "\(session.projectName) · CONTEXT.md",
                subtitle: "Project guide",
                path: ctx
            )
            return
        }
        if !session.isRunning, let ctx = model.createThreadFolder(for: session) {
            let parentName = model.studio(for: session)?.name ?? hub.name
            editingMarkdownFile = EditableMarkdownFile(
                title: "\(session.record.threadFolderName ?? session.title) · CONTEXT.md",
                subtitle: "Thread folder in \(parentName)",
                path: ctx
            )
        }
    }

    private func openHubContext(_ hub: Hub) {
        hub.ensureFolderStructure()
        editingMarkdownFile = EditableMarkdownFile(
            title: "\(hub.name) · CONTEXT.md",
            subtitle: hub.kind == .tagBacked ? "Playbook guide" : "Hub guide",
            path: hub.contextFile
        )
    }

    private func openSpaceContext(_ spoke: DisplaySpoke, in hub: Hub) {
        if hub.kind == .vertical, let raw = spoke.rawSpoke {
            let result = hub.ensureSpaceContextFile(for: raw, displayName: spoke.displayLabel)
            if raw.domainFile != result.relativeDomainFile,
               let hubIdx = model.hubs.firstIndex(where: { $0.id == hub.id }),
               let spIdx = model.hubs[hubIdx].spokes.firstIndex(where: { $0.id == raw.id }) {
                model.hubs[hubIdx].spokes[spIdx].domainFile = result.relativeDomainFile
                model.saveHubs()
            }
            editingMarkdownFile = EditableMarkdownFile(
                title: "\(spoke.name) · \(URL(fileURLWithPath: result.path).lastPathComponent)",
                subtitle: "\(hub.name) Space guide",
                path: result.path
            )
            return
        }
        // Playbook view Space: edit the Space's own guide (Studio design.md, or Project CONTEXT.md/AGENTS.md/CLAUDE.md), falling back to Playbook CONTEXT.md.
        if let studio = spoke.studio {
            studio.ensureDesignFile()
            editingMarkdownFile = EditableMarkdownFile(
                title: "\(spoke.name) · design.md",
                subtitle: "Studio guide",
                path: studio.designFile
            )
        } else if let folder = spoke.projectFolder {
            let fm = FileManager.default
            for candidate in ["CONTEXT.md", "AGENTS.md", "CLAUDE.md"] {
                let path = (folder as NSString).appendingPathComponent(candidate)
                if fm.fileExists(atPath: path) {
                    editingMarkdownFile = EditableMarkdownFile(
                        title: "\(spoke.name) · \(candidate)",
                        subtitle: "Project guide",
                        path: path
                    )
                    return
                }
            }
            hub.ensureFolderStructure()
            editingMarkdownFile = EditableMarkdownFile(
                title: "\(hub.name) · CONTEXT.md",
                subtitle: "Playbook guide",
                path: hub.contextFile
            )
        }
    }

    private func owningVerticalHub(forProjectFolder folder: String) -> Hub? {
        let norm = RuntimePaths.normalize(folder)
        return verticalHubs.first { candidate in
            candidate.spokes.contains { $0.kind == .project && $0.normalizedTarget == norm }
        }
    }

    private func openSpoke(_ spoke: DisplaySpoke, in hub: Hub) {
        if let studio = spoke.studio {
            StudioSelection.save(.studio(studio.id))
            model.showingHome = true
        } else if let folder = spoke.projectFolder, let targetHub = (hub.kind == .vertical ? hub : owningVerticalHub(forProjectFolder: folder)) {
            let norm = RuntimePaths.normalize(folder)
            if let existing = model.chats(in: targetHub).first(where: {
                guard let work = $0.record.threadFolder else { return false }
                let nw = RuntimePaths.normalize(work)
                return nw == norm || nw.hasPrefix(norm + "/")
            }) {
                model.selectedID = existing.id
            } else if let session = spoke.projectSession {
                model.selectedID = session.id
            } else {
                model.askNewChat(in: targetHub, spaceFolder: folder)
            }
        } else if let session = spoke.projectSession {
            model.selectedID = session.id
        } else if let folder = spoke.projectFolder {
            model.openProject(folder)
        }
    }

    private func startThreadInSpoke(_ spoke: DisplaySpoke, in hub: Hub) {
        if let studio = spoke.studio {
            model.askNewChat(in: studio)
        } else if let folder = spoke.projectFolder, let targetHub = (hub.kind == .vertical ? hub : owningVerticalHub(forProjectFolder: folder)) {
            model.askNewChat(in: targetHub, spaceFolder: folder)
        } else if let session = spoke.projectSession {
            _ = model.newSidechat(of: session)
        } else if let folder = spoke.projectFolder {
            model.openProject(folder)
        }
    }

    private func upsertHub(_ hub: Hub) {
        if let idx = model.hubs.firstIndex(where: { $0.id == hub.id }) {
            model.hubs[idx] = hub
        } else {
            model.hubs.append(hub)
        }
        model.saveHubs()
    }

    private func addSpoke(_ spoke: HubSpoke, to hubID: UUID) {
        guard let idx = model.hubs.firstIndex(where: { $0.id == hubID }) else { return }
        if !model.hubs[idx].spokes.contains(where: { $0.id == spoke.id }) {
            model.hubs[idx].spokes.append(spoke)
            model.saveHubs()
        }
    }

    private func removeSpoke(_ spoke: HubSpoke, from hubID: UUID) {
        guard let idx = model.hubs.firstIndex(where: { $0.id == hubID }) else { return }
        model.hubs[idx].spokes.removeAll { $0.id == spoke.id }
        model.saveHubs()
    }

    private func applySpaceRename(target: RenameSpaceTarget, name: String, role: String) {
        let cleanedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let customName: String? = (cleanedName.isEmpty || cleanedName == target.defaultName) ? nil : cleanedName
        if target.isVerticalHub,
           let spokeID = target.rawSpokeID,
           let hubIdx = model.hubs.firstIndex(where: { $0.id == target.hubID }),
           let spIdx = model.hubs[hubIdx].spokes.firstIndex(where: { $0.id == spokeID }) {
            let cleanedRole = role.trimmingCharacters(in: .whitespacesAndNewlines)
            model.hubs[hubIdx].spokes[spIdx].label = customName
            model.hubs[hubIdx].spokes[spIdx].role = cleanedRole.isEmpty ? nil : cleanedRole
            model.saveHubs()
        } else {
            SpaceIcons.shared.setName(customName, forKey: target.iconKey)
        }
    }

    private func removeHub(_ hub: Hub) {
        model.hubs.removeAll { $0.id == hub.id }
        model.saveHubs()
        if model.selectedHubID == hub.id {
            model.selectedHubID = model.activeHubs.first?.id
        }
    }

    private func togglePlaybook(_ slug: String, forProjectFolder folder: String) {
        tagRegistry.toggleTag(slug, forProject: folder)
        try? ContextTags.save(tagRegistry)
        tagRegistry = ContextTags.load()
    }

    private func scanAndImportHubs() {
        tagRegistry = ContextTags.load()
        SpaceIcons.shared.reload()
        var added = 0
        let diskHubs = Hubs.discoverOnDisk()
        for candidate in diskHubs where !model.hubs.contains(where: { $0.folder == candidate.folder || $0.name.caseInsensitiveCompare(candidate.name) == .orderedSame }) {
            model.hubs.append(candidate)
            added += 1
        }
        let tagHubs = Hubs.missingTagBackedHubs(from: tagRegistry, existing: model.hubs)
        for candidate in tagHubs {
            model.hubs.append(candidate)
            added += 1
        }
        if added > 0 {
            model.saveHubs()
            if model.selectedHubID == nil { model.selectedHubID = model.activeHubs.first?.id }
        }
    }
}

/// Isolated attention badge per Hub rail row so streaming updates in one Hub don't invalidate
/// other Hubs in the rail or the entire `HubsSidebarView`.
private struct HubRailBadge: View {
    @Environment(AppModel.self) private var model
    let hub: Hub
    let tagRegistry: ContextTagRegistry
    var showsLocal = true
    var peersWaiting = 0

    private var count: Int {
        guard showsLocal else { return peersWaiting }
        let agentSessionIDs = Set(AgentModel.shared.agents.map(\.sessionID))
        var seen = Set<UUID>()
        var total = 0

        func consider(_ session: ChatSession) {
            guard session.record.archivedAt == nil,
                  session.record.agentID == nil,
                  !agentSessionIDs.contains(session.id),
                  !model.showsInsideParentCard(session),
                  session.record.sidequestOf == nil,
                  session.record.automationID == nil,
                  seen.insert(session.id).inserted else { return }
            if Attention.shared.needsAttention(session) { total += 1 }
        }

        for session in model.indexedHubSessions(in: hub) {
            consider(session)
        }

        switch hub.kind {
        case .vertical:
            for spoke in hub.spokes {
                switch spoke.kind {
                case .studio:
                    if let id = UUID(uuidString: spoke.target), let studio = model.studio(id) {
                        for session in model.indexedStudioSessions(in: studio) { consider(session) }
                    }
                case .project:
                    for session in model.nonStudioSessions(underNormalizedFolder: spoke.normalizedTarget) {
                        consider(session)
                    }
                }
            }
        case .tagBacked:
            guard let slug = hub.tagSlug else { break }
            for studio in model.activeStudios where (studio.tags ?? []).contains(where: { ContextTag.normalizeSlug($0) == slug }) {
                for session in model.indexedStudioSessions(in: studio) { consider(session) }
            }
            for (folder, slugs) in tagRegistry.projectTags where slugs.contains(slug) {
                for session in model.nonStudioSessions(underNormalizedFolder: RuntimePaths.normalize(folder)) {
                    consider(session)
                }
            }
        }
        return total + peersWaiting
    }

    var body: some View {
        let attention = count
        if attention > 0 {
            Text("\(attention)")
                .font(.caption2.weight(.bold).monospacedDigit())
                .foregroundStyle(.white)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(Capsule().fill(Color.orange))
        }
    }
}

/// Alias kept for previews and tests.
typealias HubsView = HubsSidebarView

/// Identifies a Markdown file on disk to edit in-app via `MarkdownFileEditorSheet`.
struct EditableMarkdownFile: Identifiable, Equatable {
    var id: String { path }
    let title: String
    let subtitle: String?
    let path: String
}

/// In-app modal editor + Markdown preview for Hub, Space, and Playbook `.md` files.
struct MarkdownFileEditorSheet: View {
    let file: EditableMarkdownFile
    @Environment(\.dismiss) private var dismiss

    private enum Mode: String, CaseIterable, Identifiable {
        case edit = "Edit"
        case preview = "Preview"
        var id: String { rawValue }
    }

    @State private var original = ""
    @State private var draft = ""
    @State private var mode: Mode = .edit
    @State private var errorMessage: String?

    private var hasChanges: Bool { draft != original }

    private var displayPath: String {
        let home = NSHomeDirectory()
        if file.path.hasPrefix(home) {
            return "~" + String(file.path.dropFirst(home.count))
        }
        return file.path
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(file.title)
                            .font(.headline)
                            .lineLimit(1)
                        if hasChanges {
                            Text("Edited")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(Capsule().fill(Color.primary.opacity(0.08)))
                        }
                    }
                    Text(displayPath)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer(minLength: 8)

                Picker("Mode", selection: $mode) {
                    ForEach(Mode.allCases) { m in
                        Text(m.rawValue).tag(m)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 140)

                Button {
                    NSWorkspace.shared.selectFile(file.path, inFileViewerRootedAtPath: (file.path as NSString).deletingLastPathComponent)
                } label: {
                    Image(systemName: "folder")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .help("Reveal in Finder")

                Button {
                    NSWorkspace.shared.open(URL(fileURLWithPath: file.path))
                } label: {
                    Image(systemName: "arrow.up.forward.square")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .help("Open in external editor")
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)

            Divider()

            Group {
                if mode == .edit {
                    TextEditor(text: $draft)
                        .font(.system(.body, design: .monospaced))
                        .scrollContentBackground(.hidden)
                        .padding(10)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.03)))
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.10), lineWidth: 1))
                        .padding(16)
                } else {
                    ScrollView {
                        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
                        if trimmed.isEmpty {
                            Text("Empty file")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(20)
                        } else {
                            MarkdownText(text: draft)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(20)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()

            HStack(spacing: 10) {
                if let errorMessage {
                    Label(errorMessage, systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.red)
                        .lineLimit(1)
                } else {
                    Text(file.subtitle ?? "Saved to disk for agents to read on demand.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save") { save() }
                    .keyboardShortcut("s", modifiers: .command)
                    .disabled(!hasChanges)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
        }
        .frame(width: 680, height: 540)
        .onAppear { load() }
    }

    private func load() {
        let loaded = (try? String(contentsOfFile: file.path, encoding: .utf8)) ?? ""
        original = loaded
        draft = loaded
        errorMessage = nil
    }

    private func save() {
        do {
            let parent = (file.path as NSString).deletingLastPathComponent
            try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
            try draft.write(toFile: file.path, atomically: true, encoding: .utf8)
            original = draft
            errorMessage = nil
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

/// Compact filter-pill representation of a Space inside the Hubs sidebar.
private struct HubSpacePill: View {
    let name: String
    let kind: HubSpoke.Kind
    let iconKey: String
    let iconFolder: String?
    let threadCount: Int
    let selected: Bool
    let onSelect: () -> Void

    @State private var hovered = false
    @State private var loadedFolderImage: NSImage?

    private var customSymbol: String? {
        SpaceIcons.shared.symbol(forKey: iconKey)
    }

    private var folderImage: NSImage? {
        iconFolder.flatMap { ProjectIcons.shared.icons[$0] } ?? loadedFolderImage
    }

    private var fill: Color {
        if selected { return SessionMarks.selectedFill }
        return Color.primary.opacity(hovered ? 0.11 : 0.055)
    }

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 5) {
                if let sym = customSymbol {
                    Image(systemName: sym)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(selected ? .primary : .secondary)
                } else if let icon = folderImage {
                    Image(nsImage: icon).resizable().scaledToFit()
                        .frame(width: 13, height: 13)
                        .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
                } else {
                    Image(systemName: kind == .studio ? "paintpalette" : "folder")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(selected ? .primary : .secondary)
                }
                Text(name)
                    .font(.caption.weight(selected ? .semibold : .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                if threadCount > 0 {
                    Text("\(threadCount)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(Color.metadata)
                        .fixedSize()
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(Capsule().fill(fill))
            .overlay(
                Capsule()
                    .strokeBorder(Color.primary.opacity(selected ? 0.28 : (hovered ? 0.16 : 0.10)), lineWidth: 0.75)
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .task(id: "\(iconFolder ?? "")|\(ProjectIcons.shared.editRevision)") {
            loadedFolderImage = await ProjectIcons.shared.loadIcon(iconFolder)
        }
        .help("Filter threads by \(name) (right-click for CONTEXT.md, New Thread, Playbooks, or Rename)")
    }
}

/// Space card matching ThreadCard's exact corner radius, fill, stroke, padding, and icon header.
private struct HubSpaceCard: View {
    let name: String
    let kind: HubSpoke.Kind
    let role: String?
    let kitLabel: String?
    let iconKey: String
    let iconFolder: String?
    let threadCount: Int
    let selected: Bool
    let onSelect: () -> Void
    let onOpenContext: () -> Void
    let onNewThread: () -> Void

    @State private var hovered = false
    @State private var loadedFolderImage: NSImage?

    private var customSymbol: String? {
        SpaceIcons.shared.symbol(forKey: iconKey)
    }

    private var folderImage: NSImage? {
        iconFolder.flatMap { ProjectIcons.shared.icons[$0] } ?? loadedFolderImage
    }

    private var subtitle: String {
        [role, kitLabel]
            .compactMap { value -> String? in
                guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
                return trimmed
            }
            .joined(separator: " · ")
    }

    private var cardBackground: Color {
        if selected { return SessionMarks.selectedFill }
        return Color.primary.opacity(hovered ? 0.10 : 0.055)
    }

    var body: some View {
        Button(action: onSelect) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .center, spacing: 5) {
                    if let sym = customSymbol {
                        Image(systemName: sym)
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(.primary.opacity(0.85))
                            .frame(width: 22, height: 22, alignment: .leading)
                    } else if let icon = folderImage {
                        Image(nsImage: icon).resizable().scaledToFit()
                            .frame(width: 22, height: 22)
                            .clipShape(RoundedRectangle(cornerRadius: 5.5, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 5.5, style: .continuous).strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))
                    } else {
                        Image(systemName: kind == .studio ? "paintpalette" : "folder")
                            .font(.system(size: 16, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(width: 22, height: 22, alignment: .leading)
                    }
                    Spacer(minLength: 0)
                    HStack(spacing: 5) {
                        Button(action: onOpenContext) {
                            Image(systemName: "doc.text")
                                .font(.system(size: 11))
                                .foregroundStyle(hovered ? .primary : .secondary)
                        }
                        .buttonStyle(.plain)
                        .help("Edit \(name) CONTEXT.md")

                        Button(action: onNewThread) {
                            Image(systemName: "plus")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(hovered ? .primary : .secondary)
                        }
                        .buttonStyle(.plain)
                        .help("New thread in \(name)")

                        if threadCount > 0 {
                            Text("\(threadCount)")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(Color.metadata)
                                .fixedSize()
                        }
                    }
                }
                .frame(height: 22)

                VStack(alignment: .leading, spacing: 2) {
                    Text(name)
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.caption2)
                            .foregroundStyle(Color.metadata)
                            .lineLimit(1)
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.top, 9)
            .padding(.bottom, 11)
            .frame(maxWidth: .infinity, minHeight: 68, maxHeight: .infinity, alignment: .topLeading)
            .background(cardBackground, in: RoundedRectangle(cornerRadius: 12))
            .overlay {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(Color.primary.opacity(hovered || selected ? 0.28 : 0.12), lineWidth: 1)
            }
            .contentShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .task(id: "\(iconFolder ?? "")|\(ProjectIcons.shared.editRevision)") {
        loadedFolderImage = await ProjectIcons.shared.loadIcon(iconFolder)
    }
    }
}

/// Identifies a Space whose display name (and optional role) is being edited.
private struct RenameSpaceTarget: Identifiable {
    var id: String { "\(hubID.uuidString)-\(rawSpokeID ?? iconKey)" }
    let hubID: UUID
    let isVerticalHub: Bool
    let rawSpokeID: String?
    let iconKey: String
    let currentName: String
    let defaultName: String
    let currentRole: String
}

/// Rename any Space's display name (and role in vertical Hubs) without moving folders on disk.
private struct RenameSpaceSheet: View {
    let target: RenameSpaceTarget
    let onSave: (_ name: String, _ role: String) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var role = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Rename Space")
                    .font(.headline)
                Text("Updates how this Space appears in Hubs without renaming folders or repos on disk.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Display name")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                TextField(target.defaultName, text: $name)
                    .textFieldStyle(.roundedBorder)
            }

            if target.isVerticalHub {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Role / subtitle (optional)")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    TextField("e.g. Website, Product & Marketing, Games", text: $role)
                        .textFieldStyle(.roundedBorder)
                }
            }

            HStack {
                if name.trimmingCharacters(in: .whitespacesAndNewlines) != target.defaultName {
                    Button("Reset Name") {
                        name = target.defaultName
                    }
                    .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save") {
                    onSave(name, role)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 400)
        .onAppear {
            name = target.currentName
            role = target.currentRole
        }
    }
}

/// Identifies a Space whose icon is being customized in `SpaceIconPickerSheet`.
private struct SpaceIconTarget: Identifiable {
    var id: String { iconKey }
    let name: String
    let kind: HubSpoke.Kind
    let iconKey: String
    let iconFolder: String?
}

/// Choose a Picture or SF Symbol for any Hub Space (Project or Studio).
private struct SpaceIconPickerSheet: View {
    let target: SpaceIconTarget
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    private static let symbols: [String] = [
        "gamecontroller", "arcade.stick.console", "globe", "megaphone", "paintbrush", "paintpalette",
        "cart", "bag", "iphone", "apps.iphone", "macbook", "desktopcomputer",
        "hammer", "wrench.and.screwdriver", "sparkles", "star", "bolt", "flame",
        "camera", "photo", "film", "music.note", "book", "doc.text",
        "newspaper", "envelope", "bubble.left.and.bubble.right", "person.2", "figure.archery", "trophy",
        "target", "flag", "map", "cube", "cpu", "terminal",
        "chevron.left.forwardslash.chevron.right", "chart.bar", "dollarsign.circle", "tag", "tray", "folder",
        "archivebox", "gearshape", "cloud", "network", "printer", "lightbulb"
    ]

    @State private var loadedActiveImage: NSImage?

    private var activeSymbol: String? {
        SpaceIcons.shared.symbol(forKey: target.iconKey)
    }

    private var activeImage: NSImage? {
        target.iconFolder.flatMap { ProjectIcons.shared.icons[$0] } ?? loadedActiveImage
    }

    private var hasCustomIcon: Bool {
        if SpaceIcons.shared.hasCustomSymbol(forKey: target.iconKey) { return true }
        if let folder = target.iconFolder, ProjectIcons.shared.hasCustom(folder) { return true }
        return false
    }

    private var filteredSymbols: [String] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return Self.symbols }
        var matches = Self.symbols.filter { $0.localizedCaseInsensitiveContains(trimmed) }
        if !matches.contains(trimmed), NSImage(systemSymbolName: trimmed, accessibilityDescription: nil) != nil {
            matches.insert(trimmed, at: 0)
        }
        return matches
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.primary.opacity(0.06))
                        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.primary.opacity(0.12), lineWidth: 1))
                    if let sym = activeSymbol {
                        Image(systemName: sym)
                            .font(.system(size: 20, weight: .medium))
                            .foregroundStyle(.primary)
                    } else if let img = activeImage {
                        Image(nsImage: img).resizable().scaledToFit()
                            .frame(width: 34, height: 34)
                            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                    } else {
                        Image(systemName: target.kind == .studio ? "paintpalette" : "folder")
                            .font(.system(size: 20, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(width: 44, height: 44)

                VStack(alignment: .leading, spacing: 2) {
                    Text(target.name).font(.headline).lineLimit(1)
                    Text("Choose a picture or pick any SF Symbol")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 4)

                if let folder = target.iconFolder {
                    Button("Choose Picture\u{2026}") {
                        ProjectIcons.shared.choose(for: folder)
                        if ProjectIcons.shared.hasCustom(folder) {
                            SpaceIcons.shared.setSymbol(nil, forKey: target.iconKey)
                        }
                    }
                }
            }
            .padding(16)

            Divider()

            VStack(spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").font(.caption).foregroundStyle(.secondary)
                    TextField("Search or type any SF Symbol name\u{2026}", text: $query)
                        .textFieldStyle(.plain)
                        .font(.callout)
                    if !query.isEmpty {
                        Button { query = "" } label: {
                            Image(systemName: "xmark.circle.fill").font(.caption).foregroundStyle(.tertiary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.05)))
                .padding(.horizontal, 16)
                .padding(.top, 12)

                ScrollView {
                    let cols = Array(repeating: GridItem(.flexible(), spacing: 8), count: 6)
                    LazyVGrid(columns: cols, spacing: 8) {
                        ForEach(filteredSymbols, id: \.self) { sym in
                            let isPicked = activeSymbol == sym
                            Button {
                                SpaceIcons.shared.setSymbol(sym, forKey: target.iconKey)
                            } label: {
                                Image(systemName: sym)
                                    .font(.system(size: 16, weight: .medium))
                                    .foregroundStyle(isPicked ? .primary : .secondary)
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 40)
                                    .background(
                                        RoundedRectangle(cornerRadius: 8)
                                            .fill(isPicked ? SessionMarks.selectedFill : Color.primary.opacity(0.045))
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 8)
                                            .strokeBorder(Color.primary.opacity(isPicked ? 0.35 : 0.08), lineWidth: 1)
                                    )
                            }
                            .buttonStyle(.plain)
                            .help(sym)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 12)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()

            HStack {
                if hasCustomIcon {
                    Button("Reset to Default") {
                        SpaceIcons.shared.setSymbol(nil, forKey: target.iconKey)
                        if let folder = target.iconFolder {
                            ProjectIcons.shared.remove(for: folder)
                        }
                    }
                    .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .frame(width: 440, height: 430)
        .task(id: "\(target.iconFolder ?? "")|\(ProjectIcons.shared.editRevision)") {
            loadedActiveImage = await ProjectIcons.shared.loadIcon(target.iconFolder)
        }
    }
}

private struct HubEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var hub: Hub
    @State private var folderEdited = false
    let isNew: Bool
    let tags: [ContextTag]
    let onSave: (Hub) -> Void

    init(hub: Hub, isNew: Bool, tags: [ContextTag], onSave: @escaping (Hub) -> Void) {
        _hub = State(initialValue: hub)
        self.isNew = isNew
        self.tags = tags
        self.onSave = onSave
    }

    private var trimmedName: String { hub.name.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Form {
                Section {
                    if isNew {
                        Picker("Kind", selection: $hub.kind) {
                            Text("Hub").tag(Hub.Kind.vertical)
                            Text("By Playbook").tag(Hub.Kind.tagBacked)
                        }
                        .pickerStyle(.segmented)
                    }
                    TextField("Name", text: $hub.name, prompt: Text(hub.kind == .vertical ? "PlayCase" : "WordPress Sites"))
                        .onChange(of: hub.name) { _, next in
                            if isNew, !folderEdited, hub.kind == .vertical {
                                let clean = next.trimmingCharacters(in: .whitespacesAndNewlines)
                                hub.folder = clean.isEmpty ? "" : RuntimePaths.hubsDirectory.appendingPathComponent(clean, isDirectory: true).path
                            }
                        }
                    if hub.kind == .tagBacked {
                        Picker("Playbook", selection: Binding(
                            get: { hub.tagSlug ?? tags.first?.id ?? "" },
                            set: { slug in
                                hub.tagSlug = slug
                                if let tag = tags.first(where: { $0.id == slug }) {
                                    if isNew, !folderEdited { hub.folder = tag.folder }
                                    if trimmedName.isEmpty { hub.name = tag.displayHubTitle }
                                }
                            }
                        )) {
                            ForEach(tags) { tag in
                                Text("\(tag.name) (\(tag.id))").tag(tag.id)
                            }
                        }
                    }
                    TextField("Summary", text: Binding(get: { hub.summary ?? "" }, set: { hub.summary = $0.isEmpty ? nil : $0 }),
                              prompt: Text("Shared brand docs, Spaces, and work folders"), axis: .vertical)
                        .lineLimit(1...3)
                    TextField("Folder", text: $hub.folder, prompt: Text(RuntimePaths.hubsDirectory.appendingPathComponent("Name").path))
                        .onChange(of: hub.folder) { _, _ in folderEdited = true }
                }
            }
            .formStyle(WideFormStyle())

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(isNew ? "Create" : "Save") {
                    var saved = hub
                    saved.name = trimmedName
                    if saved.folder.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        saved.folder = saved.kind == .tagBacked
                            ? RuntimePaths.tagsDirectory.appendingPathComponent(saved.tagSlug ?? saved.name.lowercased(), isDirectory: true).path
                            : RuntimePaths.hubsDirectory.appendingPathComponent(saved.name, isDirectory: true).path
                    }
                    onSave(saved)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(trimmedName.isEmpty || (hub.kind == .tagBacked && (hub.tagSlug ?? "").isEmpty))
            }
            .padding(16)
        }
        .frame(width: 460, height: 340)
    }
}

private struct HubSpokePickerSheet: View {
    @Environment(\.dismiss) private var dismiss
    let hub: Hub
    let studios: [Studio]
    let projects: [(name: String, folder: String, session: ChatSession?)]
    /// Makes the Space (AppModel.createSpace); throws Hub.SpaceCreationError to show.
    let onCreate: (_ name: String, _ role: String?) throws -> Void
    let onAdd: (HubSpoke) -> Void
    @State private var newName = ""
    @State private var role = ""
    @State private var createError: String?

    private var existingIDs: Set<String> { Set(hub.spokes.map(\.id)) }
    private var trimmedNewName: String { newName.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedRole: String? {
        let r = role.trimmingCharacters(in: .whitespacesAndNewlines)
        return r.isEmpty ? nil : r
    }

    private func createNewSpace() {
        guard !trimmedNewName.isEmpty else { return }
        do {
            try onCreate(trimmedNewName, trimmedRole)
            dismiss()
        } catch {
            createError = (error as? Hub.SpaceCreationError)?.message ?? error.localizedDescription
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Form {
                Section("New Space") {
                    TextField("Space name", text: $newName, prompt: Text("e.g. Dogear, Marketing, Website"))
                    TextField("Optional role", text: $role, prompt: Text("e.g. iOS App, Client Site, Ads"))
                    HStack {
                        if let createError {
                            Text(createError).font(.caption).foregroundStyle(.orange)
                        }
                        Spacer()
                        Button("Create Space") { createNewSpace() }
                            .disabled(trimmedNewName.isEmpty)
                    }
                }
                if !studios.isEmpty {
                    Section("Link Existing Studio") {
                        ForEach(studios) { studio in
                            let id = "studio:\(studio.id.uuidString.uppercased())"
                            HStack {
                                Label(studio.name, systemImage: "paintpalette")
                                Spacer()
                                if existingIDs.contains(id) {
                                    Text("Added").font(.caption).foregroundStyle(.secondary)
                                } else {
                                    Button("Add") {
                                        onAdd(HubSpoke(kind: .studio, target: studio.id.uuidString, role: trimmedRole))
                                        dismiss()
                                    }
                                }
                            }
                        }
                    }
                }
                if !projects.isEmpty {
                    Section("Link Existing Project") {
                        ForEach(projects, id: \.folder) { project in
                            let id = "project:\(RuntimePaths.normalize(project.folder))"
                            HStack {
                                Label(project.name, systemImage: "folder")
                                Spacer()
                                if existingIDs.contains(id) {
                                    Text("Added").font(.caption).foregroundStyle(.secondary)
                                } else {
                                    Button("Add") {
                                        onAdd(HubSpoke(kind: .project, target: project.folder, label: project.name, role: trimmedRole))
                                        dismiss()
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .formStyle(WideFormStyle())

            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(16)
        }
        .frame(width: 460, height: 480)
    }
}

/// Dialog for moving any thread into a Hub Space (or Hub root), replacing "Make Project…".
struct MoveToSpaceSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let session: ChatSession

    @State private var selectedHubID: UUID?
    @State private var selectedSpaceFolder: String = ""
    @State private var newSpaceName = ""
    @State private var creatingNewSpace = false
    @State private var createError: String?

    private var verticalHubs: [Hub] {
        model.activeHubs.filter { $0.kind == .vertical }
    }

    private var selectedHub: Hub? {
        verticalHubs.first { $0.id == selectedHubID } ?? verticalHubs.first
    }

    private struct SpaceChoice: Identifiable, Hashable {
        let folder: String
        let name: String
        let icon: String
        var id: String { folder }
    }

    private var spacesForSelectedHub: [SpaceChoice] {
        guard let hub = selectedHub else { return [] }
        let icons = SpaceIcons.shared
        var seen: Set<String> = []
        return hub.spokes.compactMap { spoke in
            guard spoke.kind == .project else { return nil }
            let norm = spoke.normalizedTarget
            guard seen.insert(norm).inserted else { return nil }
            let key = SpaceIcons.key(studioID: nil, projectFolder: norm)
            let name = icons.name(forKey: key)
                ?? spoke.trimmedLabel
                ?? URL(fileURLWithPath: norm).lastPathComponent
            let icon = icons.symbol(forKey: key) ?? "folder"
            return SpaceChoice(folder: norm, name: name, icon: icon)
        }
    }

    private var trimmedNewSpaceName: String {
        newSpaceName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var canMove: Bool {
        guard selectedHub != nil, !session.isRunning else { return false }
        if creatingNewSpace { return !trimmedNewSpaceName.isEmpty }
        return true
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Move to Space")
                    .font(.headline)
                Text("Choose a Hub and Space for \u{201C}\(session.title)\u{201D}. Your conversation history stays intact.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 18)
            .padding(.top, 16)
            .padding(.bottom, 10)

            Divider()

            Form {
                if verticalHubs.isEmpty {
                    Text("No Hubs yet. Create a Hub first.")
                        .foregroundStyle(.secondary)
                } else {
                    Section("Hub") {
                        Picker("Hub", selection: Binding(
                            get: { selectedHub?.id ?? verticalHubs.first!.id },
                            set: { next in
                                selectedHubID = next
                                selectedSpaceFolder = ""
                                creatingNewSpace = false
                            }
                        )) {
                            ForEach(verticalHubs) { hub in
                                Label(hub.name, systemImage: "atom").tag(hub.id)
                            }
                        }
                        .labelsHidden()
                    }

                    if let hub = selectedHub {
                        Section("Space in \(hub.name)") {
                            spaceOptionRow(
                                title: "\(hub.name) (Hub root)",
                                icon: "atom",
                                selected: !creatingNewSpace && selectedSpaceFolder.isEmpty
                            ) {
                                creatingNewSpace = false
                                selectedSpaceFolder = ""
                            }

                            ForEach(spacesForSelectedHub) { space in
                                spaceOptionRow(
                                    title: space.name,
                                    icon: space.icon,
                                    selected: !creatingNewSpace && selectedSpaceFolder == space.folder
                                ) {
                                    creatingNewSpace = false
                                    selectedSpaceFolder = space.folder
                                }
                            }

                            spaceOptionRow(
                                title: "New Space\u{2026}",
                                icon: "folder.badge.plus",
                                selected: creatingNewSpace
                            ) {
                                creatingNewSpace = true
                            }

                            if creatingNewSpace {
                                TextField("Space name (e.g. Website, Marketing)", text: $newSpaceName)
                                    .padding(.leading, 22)
                                if let createError {
                                    Text(createError).font(.caption).foregroundStyle(.orange)
                                        .padding(.leading, 22)
                                }
                            }
                        }
                    }
                }
            }
            .formStyle(WideFormStyle())

            Divider()

            HStack {
                if session.isRunning {
                    Text("Wait for the current reply to finish before moving.")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Move") { performMove() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canMove)
            }
            .padding(16)
        }
        .frame(width: 440, height: 420)
        .onAppear {
            if let currentHubID = session.record.hubID, verticalHubs.contains(where: { $0.id == currentHubID }) {
                selectedHubID = currentHubID
                if let tf = session.record.threadFolder {
                    let normTF = RuntimePaths.normalize(tf)
                    if let matched = spacesForSelectedHub.first(where: { normTF == $0.folder })
                        ?? spacesForSelectedHub.first(where: { normTF.hasPrefix($0.folder + "/") }) {
                        selectedSpaceFolder = matched.folder
                    }
                }
            } else {
                selectedHubID = verticalHubs.first?.id
            }
        }
    }

    private func spaceOptionRow(title: String, icon: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .foregroundStyle(selected ? Color.accentColor : .secondary)
                    .frame(width: 18)
                Text(title)
                    .foregroundStyle(.primary)
                Spacer()
                if selected {
                    Image(systemName: "checkmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func performMove() {
        guard let hub = selectedHub else { return }
        if creatingNewSpace {
            let name = trimmedNewSpaceName
            guard !name.isEmpty else { return }
            let folder: String
            do {
                folder = try model.createSpace(named: name, inHub: hub.id).normalizedTarget
            } catch {
                createError = (error as? Hub.SpaceCreationError)?.message ?? error.localizedDescription
                return
            }
            model.move(session, toHub: model.hub(hub.id) ?? hub, spaceFolder: folder)
        } else {
            let folder = selectedSpaceFolder.isEmpty ? nil : selectedSpaceFolder
            model.move(session, toHub: hub, spaceFolder: folder)
        }
        dismiss()
    }
}

// MARK: - Hub Agent Speech Bubble

/// Speech bubble beside a single Hub Agent's avatar showing their latest check-in summary,
/// recent reply, active step, or a quick pulse of the Hub's latest work.
private struct HubAgentSpeechBubble: View {
    let agent: Companion.Agent
    let hub: Hub
    let session: ChatSession?
    let threadSessions: [ChatSession]
    let agentModel: AgentModel
    let action: () -> Void

    @State private var hovered = false

    private var isRunning: Bool {
        session?.isRunning == true || agent.isRunning == true || agentModel.runningAgents.contains(agent.id)
    }

    private var isWaiting: Bool {
        session?.isWaitingOnYou == true
    }

    private var messageInfo: (text: String, age: Date?, footer: String?) {
        let activeHubThreads = threadSessions.filter { $0.isRunning || $0.isWaitingOnYou }
        let workingCount = threadSessions.filter(\.isRunning).count
        let waitingCount = threadSessions.filter(\.isWaitingOnYou).count

        var hubFooterParts: [String] = []
        if waitingCount > 0 { hubFooterParts.append("\(waitingCount) waiting") }
        if workingCount > 0 { hubFooterParts.append("\(workingCount) working") }
        if hubFooterParts.isEmpty, let latest = threadSessions.first {
            hubFooterParts.append("Latest: \(TextClip.short(latest.title, limit: 30)) \u{00B7} \(ShortAge.string(since: latest.lastActivity))")
        }
        let hubFooter = hubFooterParts.isEmpty ? nil : hubFooterParts.joined(separator: " \u{00B7} ")

        // 1. Live step while actively working
        if isRunning {
            if let step = session?.lastActionSummary, !step.isEmpty {
                return (Self.cleanSnippet(step, limit: 130), nil, hubFooter)
            }
            return ("Working on \(hub.name)\u{2026}", nil, hubFooter)
        }

        // 2. Compare Agent's watcher summary vs latest chat reply (prefer whichever is fresher & non-empty)
        let summaryText = agent.lastSummary.map { Self.cleanSnippet($0, limit: 140) }.flatMap { $0.isEmpty ? nil : $0 }
        let replyRaw = session?.listSummary?.reply
            ?? session?.items.last(where: { $0.kind == .assistant && $0.phase == .final })?.text
            ?? session?.listSummary?.preview
        let replyText = replyRaw.map { Self.cleanSnippet($0, limit: 140) }.flatMap { $0.isEmpty ? nil : $0 }

        let summaryDate = agent.lastCheckedAt
        let replyDate = session?.lastActivity

        if let summaryText, let replyText {
            if (summaryDate ?? .distantPast) >= (replyDate ?? .distantPast) {
                return (summaryText, summaryDate, hubFooter)
            } else {
                return (replyText, replyDate, hubFooter)
            }
        }
        if let summaryText {
            return (summaryText, summaryDate, hubFooter)
        }
        if let replyText {
            return (replyText, replyDate, hubFooter)
        }

        // 3. Fallback: summarize live Hub work so the bubble is always useful
        if !activeHubThreads.isEmpty {
            let titles = activeHubThreads.prefix(2).map(\.title).joined(separator: ", ")
            return ("Active in \(hub.name): \(titles)", activeHubThreads.first?.lastActivity, nil)
        }
        if let latest = threadSessions.first {
            let detail = latest.listSummary?.reply.map { Self.cleanSnippet($0, limit: 90) }
            if let detail, !detail.isEmpty {
                return ("\(latest.title): \(detail)", latest.lastActivity, nil)
            }
            return ("Latest work: \(latest.title)", latest.lastActivity, nil)
        }
        return ("All caught up in \(hub.name). Click to chat.", nil, nil)
    }

    private static func cleanSnippet(_ raw: String, limit: Int) -> String {
        let lines = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !$0.hasPrefix("```") && !$0.hasPrefix("![") }
        let joined = lines.prefix(3).joined(separator: " ")
            .replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "__", with: "")
            .replacingOccurrences(of: "`", with: "")
            .replacingOccurrences(of: "## ", with: "")
            .replacingOccurrences(of: "# ", with: "")
            .replacingOccurrences(of: "  ", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return TextClip.short(joined, limit: limit)
    }

    var body: some View {
        let info = messageInfo
        Button(action: action) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 5) {
                    Text(agent.name)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if isWaiting {
                        Text("Needs you")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Color.attention)
                    } else if isRunning {
                        Text("Working")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                    } else if let age = info.age {
                        Text(ShortAge.string(since: age))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.tertiary)
                    }
                }

                Text(info.text)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)

                if let footer = info.footer {
                    Text(footer)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .padding(.top, 1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, 15)
            .padding(.trailing, 10)
            .padding(.vertical, 8)
            .background(
                HubSpeechBubbleShape()
                    .fill(Color.primary.opacity(hovered ? 0.08 : 0.05))
            )
            .overlay(
                HubSpeechBubbleShape()
                    .stroke(isWaiting ? Color.attention.opacity(0.6) : Color.primary.opacity(hovered ? 0.16 : 0.10), lineWidth: 1)
            )
            .contentShape(HubSpeechBubbleShape())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help("Open \(agent.name)")
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(agent.name): \(info.text)")
    }
}

/// Rounded speech bubble with a subtle left-pointing tail facing the Hub Agent's avatar.
private struct HubSpeechBubbleShape: Shape {
    var cornerRadius: CGFloat = 10
    var tailWidth: CGFloat = 6
    var tailHeight: CGFloat = 10

    func path(in rect: CGRect) -> Path {
        let minX = rect.minX + tailWidth
        let maxX = rect.maxX
        let minY = rect.minY
        let maxY = rect.maxY
        let r = min(cornerRadius, min((maxX - minX) / 2, (maxY - minY) / 2))
        let midY = min(max(rect.midY, minY + r + tailHeight / 2), maxY - r - tailHeight / 2)

        var p = Path()
        p.move(to: CGPoint(x: minX + r, y: minY))
        p.addLine(to: CGPoint(x: maxX - r, y: minY))
        p.addArc(center: CGPoint(x: maxX - r, y: minY + r), radius: r, startAngle: .degrees(-90), endAngle: .degrees(0), clockwise: false)
        p.addLine(to: CGPoint(x: maxX, y: maxY - r))
        p.addArc(center: CGPoint(x: maxX - r, y: maxY - r), radius: r, startAngle: .degrees(0), endAngle: .degrees(90), clockwise: false)
        p.addLine(to: CGPoint(x: minX + r, y: maxY))
        p.addArc(center: CGPoint(x: minX + r, y: maxY - r), radius: r, startAngle: .degrees(90), endAngle: .degrees(180), clockwise: false)
        p.addLine(to: CGPoint(x: minX, y: midY + tailHeight / 2))
        p.addLine(to: CGPoint(x: rect.minX, y: midY))
        p.addLine(to: CGPoint(x: minX, y: midY - tailHeight / 2))
        p.addLine(to: CGPoint(x: minX, y: minY + r))
        p.addArc(center: CGPoint(x: minX + r, y: minY + r), radius: r, startAngle: .degrees(180), endAngle: .degrees(270), clockwise: false)
        p.closeSubpath()
        return p
    }
}
