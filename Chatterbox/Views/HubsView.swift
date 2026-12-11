import AppKit
import SwiftUI

/// Two-tiered monochrome Hubs sidebar matching Studios:
/// - Tier 1 (left 160pt rail): Hubs and Smart Hubs (`HubRail`)
/// - Tier 2 (resizable sidebar column): Selected Hub's header, Agent, Spaces (each with CONTEXT.md),
///   rolled-up Threads, and Work folders.
/// Clicking any thread or Agent opens it in the wide right pane (`mainDetail`).
struct HubsSidebarView: View {
    var search: String = ""
    var menu: (ChatSession) -> AnyView = { _ in AnyView(EmptyView()) }
    @Environment(AppModel.self) private var model
    private let appearance = ReaderStyleSettings()
    private var desk: DeskModel { .shared }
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
    @State private var creatingSubspaceIn: Studio?
    @State private var creatingWorkFolderFor: Hub?
    @State private var newWorkFolderName = ""
    @State private var selectedSpaceFilter: String? = nil
    @State private var showAllThreads = false
    @State private var spacesExpanded = true
    @State private var workExpanded = false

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
            if let hub = selectedHub {
                hubColumn(hub)
                    .id(hub.id)
            } else {
                emptyColumn
            }
        }
        .onAppear {
            tagRegistry = ContextTags.load()
            if model.selectedHubID == nil { model.selectedHubID = model.activeHubs.first?.id }
            if desk.snapshot == nil { desk.refresh() }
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
                projects: projectCatalog()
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
        .sheet(item: $creatingSubspaceIn) { studio in
            NewSubspaceSheet(studio: studio) { name, existingFolder, openContextAfter in
                let created = model.newSubspaceChat(in: studio, named: name, existingFolder: existingFolder)
                if openContextAfter {
                    editingMarkdownFile = EditableMarkdownFile(
                        title: "\(created.session.title) · CONTEXT.md",
                        subtitle: "Subspace in \(studio.name)",
                        path: created.contextFile
                    )
                }
            }
        }
        .alert("Remove \(removingHub?.name ?? "") Hub?", isPresented: Binding(get: { removingHub != nil }, set: { if !$0 { removingHub = nil } })) {
            Button("Remove", role: .destructive) {
                if let hub = removingHub { removeHub(hub) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Removes this Hub from Chatterbox. Its folder on disk and all Spaces are kept intact.")
        }
        .alert("New Work Folder", isPresented: Binding(get: { creatingWorkFolderFor != nil }, set: { if !$0 { creatingWorkFolderFor = nil; newWorkFolderName = "" } })) {
            TextField("Folder name (e.g. arcade-launch)", text: $newWorkFolderName)
            Button("Create") {
                if let hub = creatingWorkFolderFor {
                    createWorkInitiative(named: newWorkFolderName, in: hub)
                }
                creatingWorkFolderFor = nil
                newWorkFolderName = ""
            }
            Button("Cancel", role: .cancel) {
                creatingWorkFolderFor = nil
                newWorkFolderName = ""
            }
        } message: {
            Text("Creates a folder inside \(creatingWorkFolderFor?.workDirectory ?? "work/") for shared files and deliverables.")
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
                        .help("Scan Hubs and Smart Hub Kits")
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
                    Text("SMART HUBS")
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
        let spokes = resolvedSpokes(for: hub)
        let threads = allHubThreads(for: hub, spokes: spokes)
        let attention = threads.filter { Attention.shared.needsAttention($0.session) }.count
        return Button {
            model.selectedHubID = hub.id
            selectedSpaceFilter = nil
            showAllThreads = false
            if let current = model.selectedID, threads.contains(where: { $0.session.id == current }) {
                return
            }
            if let latest = threads.first {
                model.selectedID = latest.session.id
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: hub.kind == .tagBacked ? "tag" : "circle.hexagongrid")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(width: 14)
                Text(hub.name)
                    .font(.callout)
                    .lineLimit(1)
                Spacer(minLength: 2)
                if attention > 0 {
                    Text("\(attention)")
                        .font(.caption2.weight(.bold).monospacedDigit())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Color.orange))
                }
            }
            .padding(.horizontal, 8).padding(.vertical, 6)
            .background(selected ? SessionMarks.selectedFill : .clear, in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .contextMenu {
            Button("New Hub Thread") { _ = model.newChat(in: hub) }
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

    // MARK: - Tier 2: Hub Sidebar Column (Header, Agent, Spaces, Threads, Work)

    private func hubColumn(_ hub: Hub) -> some View {
        let spokes = resolvedSpokes(for: hub)
        let agents = matchingAgents(for: hub, spokes: spokes)
        let threads = allHubThreads(for: hub, spokes: spokes)
        let initiatives = hub.workInitiatives()

        return VStack(spacing: 0) {
            hubHeader(hub)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if !agents.isEmpty {
                        agentsSection(agents)
                        Divider().opacity(0.45).padding(.vertical, 2)
                    }
                    spacesSection(hub, spokes: spokes, threads: threads)
                    Divider().opacity(0.45).padding(.vertical, 2)
                    threadsSection(hub, spokes: spokes, threads: threads)
                    Divider().opacity(0.45).padding(.vertical, 2)
                    workSection(hub, initiatives: initiatives)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 10)
            }
        }
    }

    private func hubHeader(_ hub: Hub) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(hub.name)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Text(hub.kind == .tagBacked ? "Smart Hub" : "Hub")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(Capsule().fill(Color.primary.opacity(0.07)))
                Spacer()
                Button {
                    _ = model.newChat(in: hub)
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

    private func agentsSection(_ agents: [Companion.DeskAgent]) -> some View {
        let grid = ActivitySidebar.agentGrid(width: max(0, agentsWidth - 3))
        let columns = Array(repeating: GridItem(.fixed(grid.cell), spacing: 10, alignment: .topLeading), count: grid.columns)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Text("Agents")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityAddTraits(.isHeader)
                Text("\(agents.count)")
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.tertiary)
                Spacer(minLength: 4)
            }
            .padding(.horizontal, 4)

            LazyVGrid(columns: columns, alignment: .leading, spacing: 12) {
                ForEach(agents) { agent in
                    agentCircle(agent, size: grid.cell)
                }
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { agentsWidth = $0 }
            .padding(.horizontal, 4)
        }
    }

    private func agentCircle(_ agent: Companion.DeskAgent, size: CGFloat) -> some View {
        let avatar = max(32, size - 8)
        let session = model.sessions.first { $0.id == agent.sessionID }
        let selected = model.selectedID == agent.sessionID
        let modelColor = session.map { appearance.style.color(for: $0) } ?? Color.accentColor
        let running = session?.isRunning == true || agent.isRunning == true || desk.runningAgents.contains(agent.id)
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
                Task { await desk.openWhenListed(agent.sessionID, in: model) }
            }
        } label: {
            ZStack(alignment: .bottomTrailing) {
                DeskAgentAvatar(agent: agent, size: avatar)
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
                        .fill(appearance.style.queuedColor)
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
            Button("Check Now") { Task { await desk.runAgent(agent.id) } }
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

    private func spacesSection(_ hub: Hub, spokes: [DisplaySpoke], threads: [HubThreadEntry]) -> some View {
        let counts = Dictionary(grouping: threads, by: \.sourceKey).mapValues(\.count)
        return VStack(alignment: .leading, spacing: 8) {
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
                        Text("\(spokes.count)")
                            .font(.caption2.weight(.semibold).monospacedDigit())
                            .foregroundStyle(.tertiary)
                    }
                }
                .buttonStyle(.plain)
                Spacer(minLength: 4)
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

            if spacesExpanded {
                if spokes.isEmpty {
                    Text(hub.kind == .tagBacked
                         ? "No Spaces use this Kit yet."
                         : "No Spaces added yet.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 4)
                } else {
                    CardRows(items: spokes, columns: 2, spacing: 8) { spoke in
                        let kitLabel = spoke.tags.first.map { tagRegistry.tag(for: $0)?.name ?? $0 }
                        let iconKey = SpaceIcons.key(studioID: spoke.studio?.id, projectFolder: spoke.projectFolder)
                        let iconFolder = spoke.projectFolder ?? spoke.studio?.folder
                        let usesSubspaces = spoke.studio?.usesSubspaces == true
                        HubSpaceCard(
                            name: spoke.name,
                            kind: spoke.kind,
                            role: spoke.role,
                            kitLabel: kitLabel,
                            usesSubspaces: usesSubspaces,
                            iconKey: iconKey,
                            iconFolder: iconFolder,
                            threadCount: counts[spoke.id] ?? 0,
                            selected: selectedSpaceFilter == spoke.id,
                            onSelect: {
                                selectedSpaceFilter = selectedSpaceFilter == spoke.id ? nil : spoke.id
                                showAllThreads = false
                            },
                            onOpenContext: { openSpaceContext(spoke, in: hub) },
                            onNewThread: {
                                if let studio = spoke.studio, studio.usesSubspaces {
                                    creatingSubspaceIn = studio
                                } else {
                                    startThreadInSpoke(spoke)
                                }
                            }
                        )
                        .contextMenu {
                            if let studio = spoke.studio {
                                Button("New Subspace\u{2026}") { creatingSubspaceIn = studio }
                                Button("New Thread in \(spoke.name)") { startThreadInSpoke(spoke) }
                            } else {
                                Button("New Thread in \(spoke.name)") { startThreadInSpoke(spoke) }
                            }
                            Button("Edit CONTEXT.md") { openSpaceContext(spoke, in: hub) }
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
                            Button("Open \(spoke.kind == .studio ? "Studio" : "Project")") { openSpoke(spoke) }
                            if let studio = spoke.studio {
                                Divider()
                                Button {
                                    model.setStudioSubspaces(!studio.usesSubspaces, for: studio.id)
                                } label: {
                                    if studio.usesSubspaces {
                                        Label("Use Subspaces", systemImage: "checkmark")
                                    } else {
                                        Text("Use Subspaces")
                                    }
                                }
                            }
                            if hub.kind == .vertical, let raw = spoke.rawSpoke {
                                Divider()
                                Button("Remove from Hub", role: .destructive) { removeSpoke(raw, from: hub.id) }
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - Threads Section (reuses ThreadCard + CardRows matching Activity/Projects/Studios)

    private struct HubThreadEntry: Identifiable {
        var id: UUID { session.id }
        var session: ChatSession
        var sourceKey: String
        var sourceName: String
        var sourceIcon: String
        var summary: StudioSessionSummary
    }

    private func threadsSection(_ hub: Hub, spokes: [DisplaySpoke], threads: [HubThreadEntry]) -> some View {
        let activeFilter = selectedSpaceFilter.flatMap { key in
            (key == "hub" || spokes.contains(where: { $0.id == key })) ? key : nil
        }
        let filtered = activeFilter.map { key in threads.filter { $0.sourceKey == key } } ?? threads
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let searched = query.isEmpty ? filtered : filtered.filter { entry in
            entry.session.title.localizedCaseInsensitiveContains(query)
                || entry.sourceName.localizedCaseInsensitiveContains(query)
                || entry.summary.note.localizedCaseInsensitiveContains(query)
        }
        let limit = 20
        let visible = showAllThreads ? searched : Array(searched.prefix(limit))
        let activeFilterLabel: String? = activeFilter.flatMap { key in
            if key == "hub" { return "Hub" }
            return spokes.first(where: { $0.id == key })?.displayLabel
        }

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("Threads")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityAddTraits(.isHeader)
                Text("\(searched.count)")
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
            }
            .padding(.horizontal, 4)

            if searched.isEmpty {
                Text(query.isEmpty ? "No active threads yet." : "No matching threads.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 6)
            } else {
                CardRows(items: visible, columns: 2, spacing: 8) { entry in
                    ThreadCard(
                        session: entry.session,
                        expanded: false,
                        iconOnly: false,
                        selected: model.selectedID == entry.session.id,
                        showsThumbnail: false
                    ) {
                        model.selectedID = entry.session.id
                        Attention.shared.markSeen(entry.session.id)
                    }
                    .contextMenu {
                        if let subFolder = entry.session.record.subspaceFolder,
                           let subName = entry.session.record.subspaceName {
                            Button("Edit Subspace CONTEXT.md") {
                                let studioName = model.studio(for: entry.session)?.name ?? entry.sourceName
                                let ctx = Studio.ensureSubspace(at: subFolder, name: entry.session.title, studioName: studioName)
                                editingMarkdownFile = EditableMarkdownFile(
                                    title: "\(subName) · CONTEXT.md",
                                    subtitle: "Subspace in \(studioName)",
                                    path: ctx
                                )
                            }
                            Divider()
                        } else if let studio = model.studio(for: entry.session), !entry.session.isRunning {
                            Button("Make Subspace (Folder + CONTEXT.md)") {
                                if let ctx = model.createSubspace(for: entry.session) {
                                    editingMarkdownFile = EditableMarkdownFile(
                                        title: "\(entry.session.record.subspaceName ?? entry.session.title) · CONTEXT.md",
                                        subtitle: "Subspace in \(studio.name)",
                                        path: ctx
                                    )
                                }
                            }
                            Divider()
                        }
                        menu(entry.session)
                    }
                }
                if searched.count > limit {
                    Button(showAllThreads ? "Show fewer" : "Show all \(searched.count)") {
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
    }

    // MARK: - Work Section

    private func workSection(_ hub: Hub, initiatives: [(name: String, path: String, modified: Date)]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) { workExpanded.toggle() }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: workExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 10)
                        Text("Work")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .accessibilityAddTraits(.isHeader)
                        Text("\(initiatives.count)")
                            .font(.caption2.weight(.semibold).monospacedDigit())
                            .foregroundStyle(.tertiary)
                    }
                }
                .buttonStyle(.plain)
                Spacer(minLength: 4)
                Button {
                    creatingWorkFolderFor = hub
                } label: {
                    Image(systemName: "plus").font(.caption)
                }
                .buttonStyle(.borderless)
                .help("New Work Folder")
                Button {
                    hub.ensureFolderStructure()
                    NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: hub.workDirectory)
                } label: {
                    Image(systemName: "folder").font(.caption).foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .help("Reveal work/ in Finder")
            }
            .padding(.horizontal, 4)

            if workExpanded {
                if initiatives.isEmpty {
                    Text("No work folders yet.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 4)
                } else {
                    VStack(spacing: 2) {
                        ForEach(initiatives, id: \.path) { item in
                            Button {
                                NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: item.path)
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "folder")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .frame(width: 14)
                                    Text(item.name)
                                        .font(.callout)
                                        .lineLimit(1)
                                    Spacer()
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
    }

    private var emptyColumn: some View {
        VStack(spacing: 10) {
            Image(systemName: "circle.hexagongrid")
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
        for session in model.sidebarProjects {
            guard let folder = session.record.projectFolder else { continue }
            let norm = RuntimePaths.normalize(folder)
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

    private func matchingAgents(for hub: Hub, spokes: [DisplaySpoke]) -> [Companion.DeskAgent] {
        let studioIDs = Set(spokes.compactMap { $0.studio?.id.uuidString.uppercased() })
        let projectPaths = Set(spokes.compactMap { $0.projectFolder.map(RuntimePaths.normalize) })
        let hubIDString = hub.id.uuidString.uppercased()
        return desk.agents.filter { agent in
            agent.effectiveScopes.contains { scope in
                if scope.kind == "hub", let sid = scope.scopeID, sid.uppercased() == hubIDString { return true }
                if scope.kind == "studio", let sid = scope.scopeID, studioIDs.contains(sid.uppercased()) { return true }
                if scope.kind == "project", let path = scope.scopeID, !path.isEmpty, projectPaths.contains(RuntimePaths.normalize(path)) { return true }
                return false
            }
        }
    }

    private func resolvedSpokes(for hub: Hub) -> [DisplaySpoke] {
        let projects = projectCatalog()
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
                    let match = projects.first { $0.folder == norm }
                    let defaultName = match?.name ?? URL(fileURLWithPath: norm).lastPathComponent
                    let iconKey = SpaceIcons.key(studioID: nil, projectFolder: norm)
                    let name = spoke.trimmedLabel ?? SpaceIcons.shared.name(forKey: iconKey) ?? defaultName
                    let tags = tagRegistry.slugs(forProject: norm)
                    return DisplaySpoke(id: spoke.id, rawSpoke: spoke, kind: .project, name: name, defaultName: defaultName, displayLabel: name, role: spoke.role, tags: tags, studio: nil, projectFolder: norm, projectSession: match?.session)
                }
            }
        case .tagBacked:
            guard let slug = hub.tagSlug else { return [] }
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

    private func allHubThreads(for hub: Hub, spokes: [DisplaySpoke]) -> [HubThreadEntry] {
        var seen = Set<UUID>()
        var entries: [HubThreadEntry] = []

        let agentSessionIDs = Set(desk.agents.map(\.sessionID))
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
                sourceIcon: icon,
                summary: StudioSessionSummary(session)
            ))
        }

        for session in model.chats(in: hub) {
            appendSession(session, key: "hub", name: "Hub", icon: "circle.hexagongrid")
        }

        for spoke in spokes {
            if let studio = spoke.studio {
                for session in model.chats(in: studio) {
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
                } else {
                    for session in model.activeSessions where session.record.studioID == nil {
                        let pf = (session.record.worktreeOf ?? session.record.projectFolder).map(RuntimePaths.normalize)
                        if pf == norm {
                            appendSession(session, key: spoke.id, name: spoke.displayLabel, icon: "folder")
                        }
                    }
                }
            }
        }

        func rank(_ status: StudioSessionStatus) -> Int {
            switch status {
            case .needsYou: 0
            case .working: 1
            case .review: 2
            case .idle: 3
            }
        }
        return entries.sorted { a, b in
            let ra = rank(a.summary.status), rb = rank(b.summary.status)
            if ra != rb { return ra < rb }
            return a.summary.lastActivity > b.summary.lastActivity
        }
    }

    private func openHubContext(_ hub: Hub) {
        hub.ensureFolderStructure()
        editingMarkdownFile = EditableMarkdownFile(
            title: "\(hub.name) · CONTEXT.md",
            subtitle: hub.kind == .tagBacked ? "Smart Hub guide" : "Hub guide",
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
        // Smart Hub Space: edit the Space's own guide (Studio design.md, or Project CONTEXT.md/AGENTS.md/CLAUDE.md), falling back to Hub CONTEXT.md.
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
                subtitle: "Smart Hub guide",
                path: hub.contextFile
            )
        }
    }

    private func openSpoke(_ spoke: DisplaySpoke) {
        if let studio = spoke.studio {
            StudioSelection.save(.studio(studio.id))
            model.showingHome = true
        } else if let session = spoke.projectSession {
            model.selectedID = session.id
        } else if let folder = spoke.projectFolder {
            model.openProject(folder)
        }
    }

    private func startThreadInSpoke(_ spoke: DisplaySpoke) {
        if let studio = spoke.studio {
            _ = model.newChat(in: studio)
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

    private func createWorkInitiative(named raw: String, in hub: Hub) {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "/", with: "-")
        guard !cleaned.isEmpty else { return }
        hub.ensureFolderStructure()
        let path = (hub.workDirectory as NSString).appendingPathComponent(cleaned)
        try? FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        workExpanded = true
    }

    private func scanAndImportHubs() {
        tagRegistry = ContextTags.load()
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

/// Alias kept for previews and tests.
typealias HubsView = HubsSidebarView

/// Identifies a Markdown file on disk to edit in-app via `MarkdownFileEditorSheet`.
struct EditableMarkdownFile: Identifiable, Equatable {
    var id: String { path }
    let title: String
    let subtitle: String?
    let path: String
}

/// In-app modal editor + Markdown preview for Hub, Space, and Kit `.md` files.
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

/// Space card matching ThreadCard's exact corner radius, fill, stroke, padding, and icon header.
private struct HubSpaceCard: View {
    let name: String
    let kind: HubSpoke.Kind
    let role: String?
    let kitLabel: String?
    var usesSubspaces: Bool = false
    let iconKey: String
    let iconFolder: String?
    let threadCount: Int
    let selected: Bool
    let onSelect: () -> Void
    let onOpenContext: () -> Void
    let onNewThread: () -> Void

    @State private var hovered = false

    private var customSymbol: String? {
        SpaceIcons.shared.symbol(forKey: iconKey)
    }

    private var folderImage: NSImage? {
        iconFolder.flatMap { ProjectIcons.shared.icons[$0] }
    }

    private var subtitle: String {
        [role, kitLabel, usesSubspaces ? "Subspaces" : nil]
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
                        .help(usesSubspaces ? "New Subspace in \(name)" : "New thread in \(name)")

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
        .task(id: iconFolder) { ProjectIcons.shared.load(iconFolder) }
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

    private var activeSymbol: String? {
        SpaceIcons.shared.symbol(forKey: target.iconKey)
    }

    private var activeImage: NSImage? {
        target.iconFolder.flatMap { ProjectIcons.shared.icons[$0] }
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
        .task(id: target.iconFolder) { ProjectIcons.shared.load(target.iconFolder) }
    }
}

/// Create or attach a Subspace (dedicated subfolder + CONTEXT.md) inside a Studio.
struct NewSubspaceSheet: View {
    let studio: Studio
    let onCreate: (_ name: String, _ existingFolder: String?, _ openContextAfter: Bool) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var selectedExistingPath: String? = nil
    @State private var openContextAfter = true

    private var existingFolders: [(name: String, path: String)] {
        studio.existingSubspaceFolders()
    }

    private var previewSlug: String {
        if let existing = selectedExistingPath {
            return URL(fileURLWithPath: existing).lastPathComponent
        }
        return Studio.subspaceSlug(from: name.isEmpty ? "my-subspace" : name)
    }

    private var canCreate: Bool {
        selectedExistingPath != nil || !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text("New Subspace in \(studio.name)")
                    .font(.headline)
                Text("Creates a dedicated subfolder and CONTEXT.md for this thread while keeping \(studio.name)'s design guide and Hub context.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Subspace name")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                TextField("e.g. Banner Fall, Fathom, Pinball", text: $name)
                    .textFieldStyle(.roundedBorder)
                    .onChange(of: name) { _, newValue in
                        if !newValue.isEmpty { selectedExistingPath = nil }
                    }
                Text("\(studio.folder)/\(previewSlug)/CONTEXT.md")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            if !existingFolders.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Or attach an existing folder in \(studio.name)")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 3) {
                            ForEach(existingFolders, id: \.path) { item in
                                let picked = selectedExistingPath == item.path
                                Button {
                                    if picked {
                                        selectedExistingPath = nil
                                    } else {
                                        selectedExistingPath = item.path
                                        name = item.name
                                    }
                                } label: {
                                    HStack(spacing: 7) {
                                        Image(systemName: "folder")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                        Text(item.name)
                                            .font(.callout)
                                            .lineLimit(1)
                                        Spacer()
                                        if FileManager.default.fileExists(atPath: Studio.subspaceContextFile(for: item.path)) {
                                            Text("CONTEXT.md")
                                                .font(.caption2)
                                                .foregroundStyle(.tertiary)
                                        }
                                    }
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 5)
                                    .background(picked ? SessionMarks.selectedFill : Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 6))
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .frame(maxHeight: 150)
                }
            }

            Toggle("Open CONTEXT.md editor after creating", isOn: $openContextAfter)
                .font(.callout)

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Create Subspace") {
                    onCreate(name, selectedExistingPath, openContextAfter)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!canCreate)
            }
        }
        .padding(20)
        .frame(width: 460)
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
                            Text("Smart Hub (by Kit)").tag(Hub.Kind.tagBacked)
                        }
                        .pickerStyle(.segmented)
                    }
                    TextField("Name", text: $hub.name, prompt: Text(hub.kind == .vertical ? "PlayCase" : "iPhone Apps"))
                        .onChange(of: hub.name) { _, next in
                            if isNew, !folderEdited, hub.kind == .vertical {
                                let clean = next.trimmingCharacters(in: .whitespacesAndNewlines)
                                hub.folder = clean.isEmpty ? "" : RuntimePaths.hubsDirectory.appendingPathComponent(clean, isDirectory: true).path
                            }
                        }
                    if hub.kind == .tagBacked {
                        Picker("Kit", selection: Binding(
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
    let onAdd: (HubSpoke) -> Void
    @State private var role = ""

    private var existingIDs: Set<String> { Set(hub.spokes.map(\.id)) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Form {
                Section {
                    TextField("Optional role label", text: $role, prompt: Text("e.g. Website, Marketing, iOS App"))
                }
                Section("Studios") {
                    ForEach(studios) { studio in
                        let id = "studio:\(studio.id.uuidString.uppercased())"
                        HStack {
                            Label(studio.name, systemImage: "paintpalette")
                            Spacer()
                            if existingIDs.contains(id) {
                                Text("Added").font(.caption).foregroundStyle(.secondary)
                            } else {
                                Button("Add") {
                                    let r = role.trimmingCharacters(in: .whitespacesAndNewlines)
                                    onAdd(HubSpoke(kind: .studio, target: studio.id.uuidString, role: r.isEmpty ? nil : r))
                                    dismiss()
                                }
                            }
                        }
                    }
                }
                Section("Projects") {
                    ForEach(projects, id: \.folder) { project in
                        let id = "project:\(RuntimePaths.normalize(project.folder))"
                        HStack {
                            Label(project.name, systemImage: "folder")
                            Spacer()
                            if existingIDs.contains(id) {
                                Text("Added").font(.caption).foregroundStyle(.secondary)
                            } else {
                                Button("Add") {
                                    let r = role.trimmingCharacters(in: .whitespacesAndNewlines)
                                    onAdd(HubSpoke(kind: .project, target: project.folder, role: r.isEmpty ? nil : r))
                                    dismiss()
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
