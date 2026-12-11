import AppKit
import SwiftUI

/// Two-tiered monochrome Hubs sidebar matching Studios:
/// - Tier 1 (left 160pt rail): Hubs and Smart Hubs (`HubRail`)
/// - Tier 2 (resizable sidebar column): Selected Hub's header, Agent, Spaces (each with CONTEXT.md),
///   rolled-up Threads, and Work folders.
/// Clicking any thread or Agent opens it in the wide right pane (`mainDetail`).
struct HubsSidebarView: View {
    var search: String = ""
    @Environment(AppModel.self) private var model
    private var desk: DeskModel { .shared }
    @State private var tagRegistry = ContextTags.load()
    @State private var editingHub: Hub?
    @State private var isCreatingNew = false
    @State private var linkingHub: Hub?
    @State private var toolsHub: Hub?
    @State private var removingHub: Hub?
    @State private var creatingWorkFolderFor: Hub?
    @State private var newWorkFolderName = ""
    @State private var selectedSpaceFilter: String? = nil
    @State private var showAllThreads = false
    @State private var spacesExpanded = true
    @State private var workExpanded = false
    @State private var hoveredSpaceID: String? = nil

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
            Button("Open CONTEXT.md") {
                hub.ensureFolderStructure()
                NSWorkspace.shared.open(URL(fileURLWithPath: hub.contextFile))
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
                VStack(alignment: .leading, spacing: 14) {
                    if !agents.isEmpty {
                        agentsSection(agents)
                    }
                    spacesSection(hub, spokes: spokes, threads: threads)
                    threadsSection(hub, spokes: spokes, threads: threads)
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
                    Button("Open CONTEXT.md") {
                        hub.ensureFolderStructure()
                        NSWorkspace.shared.open(URL(fileURLWithPath: hub.contextFile))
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
                    hub.ensureFolderStructure()
                    NSWorkspace.shared.open(URL(fileURLWithPath: hub.contextFile))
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

    // MARK: - Agent Section

    private func agentsSection(_ agents: [Companion.DeskAgent]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(agents.count == 1 ? "AGENT" : "AGENTS")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 4)

            ForEach(agents) { agent in
                let isSelected = model.selectedID == agent.sessionID
                let session = model.sessions.first { $0.id == agent.sessionID }
                let attention = session.map { Attention.shared.needsAttention($0) } ?? false
                Button {
                    model.selectedID = agent.sessionID
                } label: {
                    HStack(spacing: 8) {
                        DeskAgentAvatar(agent: agent, size: 22)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(agent.name)
                                .font(.callout.weight(.medium))
                                .lineLimit(1)
                            Text(agent.displayScopeLabel)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 4)
                        if attention {
                            Circle().fill(Color.orange).frame(width: 7, height: 7)
                        } else if session?.isRunning == true {
                            ActivitySpinner(color: .secondary).frame(width: 11, height: 11)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .background(isSelected ? SessionMarks.selectedFill : Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 7))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Open \(agent.name)")
            }
        }
    }

    // MARK: - Spaces Section (list with CONTEXT.md + quick new thread)

    private struct DisplaySpoke: Identifiable {
        var id: String
        var rawSpoke: HubSpoke?
        var kind: HubSpoke.Kind
        var name: String
        var displayLabel: String
        var role: String?
        var tags: [String]
        var studio: Studio?
        var projectFolder: String?
        var projectSession: ChatSession?
    }

    private func spacesSection(_ hub: Hub, spokes: [DisplaySpoke], threads: [HubThreadEntry]) -> some View {
        let counts = Dictionary(grouping: threads, by: \.sourceKey).mapValues(\.count)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) { spacesExpanded.toggle() }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: spacesExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 10)
                        Text("SPACES")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Text("\(spokes.count)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.tertiary)
                    }
                }
                .buttonStyle(.plain)
                Spacer()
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
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                } else {
                    VStack(spacing: 2) {
                        ForEach(spokes) { spoke in
                            spaceRow(hub, spoke: spoke, threadCount: counts[spoke.id] ?? 0)
                        }
                    }
                }
            }
        }
    }

    private func spaceRow(_ hub: Hub, spoke: DisplaySpoke, threadCount: Int) -> some View {
        let isFiltered = selectedSpaceFilter == spoke.id
        let isHovered = hoveredSpaceID == spoke.id
        let kitLabel = spoke.tags.first.map { tagRegistry.tag(for: $0)?.name ?? $0 }

        return HStack(spacing: 6) {
            Button {
                selectedSpaceFilter = isFiltered ? nil : spoke.id
                showAllThreads = false
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: spoke.kind == .studio ? "paintpalette" : "folder")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(width: 14)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(spoke.name)
                            .font(.callout)
                            .lineLimit(1)
                        HStack(spacing: 4) {
                            if let role = spoke.role, !role.isEmpty {
                                Text(role)
                            }
                            if let kitLabel {
                                if let role = spoke.role, !role.isEmpty { Text("·") }
                                Text(kitLabel)
                            }
                        }
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            // Per-Space CONTEXT.md + New Thread micro-actions
            HStack(spacing: 4) {
                Button {
                    openSpaceContext(spoke, in: hub)
                } label: {
                    Image(systemName: "doc.text")
                        .font(.caption)
                        .foregroundStyle(isHovered ? .primary : .secondary)
                }
                .buttonStyle(.borderless)
                .help("Open \(spoke.name) CONTEXT.md")

                Button {
                    startThreadInSpoke(spoke)
                } label: {
                    Image(systemName: "plus")
                        .font(.caption)
                        .foregroundStyle(isHovered ? .primary : .secondary)
                }
                .buttonStyle(.borderless)
                .help("New thread in \(spoke.name)")

                if threadCount > 0 {
                    Text("\(threadCount)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                        .frame(minWidth: 14, alignment: .trailing)
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(isFiltered ? SessionMarks.selectedFill : (isHovered ? Color.primary.opacity(0.04) : .clear),
                    in: RoundedRectangle(cornerRadius: 6))
        .onHover { hovering in hoveredSpaceID = hovering ? spoke.id : (hoveredSpaceID == spoke.id ? nil : hoveredSpaceID) }
        .contextMenu {
            Button("New Thread in \(spoke.name)") { startThreadInSpoke(spoke) }
            Button("Open CONTEXT.md") { openSpaceContext(spoke, in: hub) }
            Button("Open \(spoke.kind == .studio ? "Studio" : "Project")") { openSpoke(spoke) }
            if hub.kind == .vertical, let raw = spoke.rawSpoke {
                Divider()
                Button("Remove from Hub", role: .destructive) { removeSpoke(raw, from: hub.id) }
            }
        }
    }

    // MARK: - Threads Section (opens in wide right view)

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

        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Text("THREADS")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text("\(searched.count)")
                    .font(.caption2.monospacedDigit())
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
                Spacer()
            }
            .padding(.horizontal, 4)

            if searched.isEmpty {
                Text(query.isEmpty ? "No active threads yet." : "No matching threads.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
            } else {
                VStack(spacing: 2) {
                    ForEach(visible) { entry in
                        threadRow(entry, showSpacePill: activeFilter == nil)
                    }
                }
                if searched.count > limit {
                    Button(showAllThreads ? "Show fewer" : "Show all \(searched.count)") {
                        showAllThreads.toggle()
                    }
                    .font(.caption)
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.top, 4)
                }
            }
        }
    }

    private func threadRow(_ entry: HubThreadEntry, showSpacePill: Bool) -> some View {
        let isSelected = model.selectedID == entry.session.id
        return Button {
            model.selectedID = entry.session.id
        } label: {
            HStack(alignment: .top, spacing: 7) {
                SessionProviderIcon(session: entry.session, size: 14)
                    .padding(.top, 2)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text(entry.session.title)
                            .font(.callout.weight(isSelected ? .medium : .regular))
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        if entry.summary.status == .needsYou {
                            Image(systemName: "exclamationmark.circle.fill")
                                .font(.caption2)
                                .foregroundStyle(Color.attention)
                        } else if entry.summary.status == .working {
                            ActivitySpinner(color: .secondary).frame(width: 10, height: 10)
                        } else if entry.summary.status == .review {
                            Circle().fill(Color.primary.opacity(0.5)).frame(width: 6, height: 6)
                        }
                    }
                    HStack(spacing: 5) {
                        if showSpacePill {
                            Text(entry.sourceName)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Text("·").font(.caption2).foregroundStyle(.tertiary)
                        }
                        Text(entry.summary.note)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(isSelected ? SessionMarks.selectedFill : .clear, in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Work Section

    private func workSection(_ hub: Hub, initiatives: [(name: String, path: String, modified: Date)]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) { workExpanded.toggle() }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: workExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 10)
                        Text("WORK")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Text("\(initiatives.count)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.tertiary)
                    }
                }
                .buttonStyle(.plain)
                Spacer()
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
                        .padding(.horizontal, 8)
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
                    let name = studio?.name ?? "Studio \(spoke.target.prefix(8))"
                    let tags = (studio?.tags ?? []).map(ContextTag.normalizeSlug).sorted()
                    return DisplaySpoke(id: spoke.id, rawSpoke: spoke, kind: .studio, name: name, displayLabel: name, role: spoke.role, tags: tags, studio: studio, projectFolder: nil, projectSession: nil)
                case .project:
                    let norm = spoke.normalizedTarget
                    let match = projects.first { $0.folder == norm }
                    let name = match?.name ?? URL(fileURLWithPath: norm).lastPathComponent
                    let tags = tagRegistry.slugs(forProject: norm)
                    return DisplaySpoke(id: spoke.id, rawSpoke: spoke, kind: .project, name: name, displayLabel: name, role: spoke.role, tags: tags, studio: nil, projectFolder: norm, projectSession: match?.session)
                }
            }
        case .tagBacked:
            guard let slug = hub.tagSlug else { return [] }
            var list: [DisplaySpoke] = []
            for studio in model.activeStudios where (studio.tags ?? []).contains(where: { ContextTag.normalizeSlug($0) == slug }) {
                list.append(DisplaySpoke(
                    id: "studio:\(studio.id.uuidString)",
                    rawSpoke: nil,
                    kind: .studio,
                    name: studio.name,
                    displayLabel: studio.name,
                    role: "Studio",
                    tags: (studio.tags ?? []).map(ContextTag.normalizeSlug).sorted(),
                    studio: studio,
                    projectFolder: nil,
                    projectSession: nil
                ))
            }
            for project in projects where tagRegistry.slugs(forProject: project.folder).contains(slug) {
                list.append(DisplaySpoke(
                    id: "project:\(project.folder)",
                    rawSpoke: nil,
                    kind: .project,
                    name: project.name,
                    displayLabel: project.name,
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

        func appendSession(_ session: ChatSession, key: String, name: String, icon: String) {
            guard session.record.archivedAt == nil,
                  session.record.agentID == nil,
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

    private func openSpaceContext(_ spoke: DisplaySpoke, in hub: Hub) {
        if hub.kind == .vertical, let raw = spoke.rawSpoke {
            let result = hub.ensureSpaceContextFile(for: raw, displayName: spoke.displayLabel)
            if raw.domainFile != result.relativeDomainFile,
               let hubIdx = model.hubs.firstIndex(where: { $0.id == hub.id }),
               let spIdx = model.hubs[hubIdx].spokes.firstIndex(where: { $0.id == raw.id }) {
                model.hubs[hubIdx].spokes[spIdx].domainFile = result.relativeDomainFile
                model.saveHubs()
            }
            NSWorkspace.shared.open(URL(fileURLWithPath: result.path))
            return
        }
        // Smart Hub Space: open the Space's own guide (Studio design.md, or Project AGENTS.md/CLAUDE.md), falling back to Hub CONTEXT.md.
        if let studio = spoke.studio {
            studio.ensureDesignFile()
            NSWorkspace.shared.open(URL(fileURLWithPath: studio.designFile))
        } else if let folder = spoke.projectFolder {
            let fm = FileManager.default
            for candidate in ["CONTEXT.md", "AGENTS.md", "CLAUDE.md"] {
                let path = (folder as NSString).appendingPathComponent(candidate)
                if fm.fileExists(atPath: path) {
                    NSWorkspace.shared.open(URL(fileURLWithPath: path))
                    return
                }
            }
            hub.ensureFolderStructure()
            NSWorkspace.shared.open(URL(fileURLWithPath: hub.contextFile))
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
