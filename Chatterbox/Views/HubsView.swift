import AppKit
import SwiftUI

/// Top-level Hubs view: left rail listing Vertical Hubs (e.g. PlayCase, USA Archery) and
/// Tag-Backed Hubs (e.g. iPhone Apps for `#ios-app`), and a right overview pane with the
/// Factory header, Spokes strip, active Hub threads, linked Desk tasks, and nested `work/` folders.
struct HubsView: View {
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
    @State private var statusBanner: String?
    @State private var threadFilterKey = "all"
    @State private var showAllThreads = false

    private var verticalHubs: [Hub] {
        model.activeHubs.filter { $0.kind == .vertical }
    }
    private var tagBackedHubs: [Hub] {
        model.activeHubs.filter { $0.kind == .tagBacked }
    }
    private var selectedHub: Hub? {
        if let id = model.selectedHubID, let match = model.activeHubs.first(where: { $0.id == id }) {
            return match
        }
        return model.activeHubs.first
    }

    var body: some View {
        HStack(spacing: 0) {
            hubRail
                .frame(width: 240)
            Divider()
            if let hub = selectedHub {
                hubOverview(hub)
                    .id(hub.id)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                emptyState
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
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
            Text("Removes this Hub from Chatterbox. Its folder on disk and all linked Projects and Studios are kept intact.")
        }
        .alert("New Initiative Folder", isPresented: Binding(get: { creatingWorkFolderFor != nil }, set: { if !$0 { creatingWorkFolderFor = nil; newWorkFolderName = "" } })) {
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

    // MARK: - Left Rail

    private var hubRail: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Text("Hubs")
                    .font(.headline)
                Spacer()
                Button {
                    scanAndImportHubs()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.callout)
                }
                .buttonStyle(.borderless)
                .help("Scan ~/Chatterbox/Hubs and Smart Hub Kits")
                Button {
                    isCreatingNew = true
                    editingHub = Hub(name: "", kind: .vertical, folder: "")
                } label: {
                    Image(systemName: "plus")
                        .font(.callout)
                }
                .buttonStyle(.borderless)
                .help("Create a new Hub")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)

            Divider()

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    if !verticalHubs.isEmpty {
                        railSectionHeader("Hubs")
                        ForEach(verticalHubs) { hub in
                            hubRailRow(hub, selected: selectedHub?.id == hub.id)
                        }
                    }
                    if !tagBackedHubs.isEmpty {
                        railSectionHeader("Smart Hubs")
                        ForEach(tagBackedHubs) { hub in
                            hubRailRow(hub, selected: selectedHub?.id == hub.id)
                        }
                    }
                    if model.activeHubs.isEmpty {
                        Text("No Hubs yet.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 14)
                            .padding(.top, 16)
                    }
                }
                .padding(.vertical, 8)
                .padding(.horizontal, 8)
            }

            if let statusBanner {
                Divider()
                Text(statusBanner)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .background(Color.primary.opacity(0.02))
    }

    private func railSectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.secondary)
            .textCase(.uppercase)
            .padding(.horizontal, 8)
            .padding(.top, 8)
            .padding(.bottom, 2)
    }

    private func hubRailRow(_ hub: Hub, selected: Bool) -> some View {
        let spokes = resolvedSpokes(for: hub)
        let spokeCount = spokes.count
        let threads = allHubThreads(for: hub, spokes: spokes)
        let threadCount = threads.count
        let needsAttention = threads.contains { Attention.shared.needsAttention($0.session) }
        return Button {
            model.selectedHubID = hub.id
            threadFilterKey = "all"
            showAllThreads = false
        } label: {
            HStack(spacing: 8) {
                Image(systemName: hub.kind == .tagBacked ? "tag.circle" : "circle.hexagongrid")
                    .font(.callout)
                    .foregroundStyle(selected ? Color.accentColor : .secondary)
                    .frame(width: 18)
                VStack(alignment: .leading, spacing: 1) {
                    Text(hub.name)
                        .font(.callout.weight(selected ? .semibold : .regular))
                        .lineLimit(1)
                    HStack(spacing: 4) {
                        if hub.kind == .tagBacked, let slug = hub.tagSlug {
                            Text(tagRegistry.tag(for: slug)?.name ?? slug)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Text("\(spokeCount) space\(spokeCount == 1 ? "" : "s")")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        if threadCount > 0 {
                            Text("· \(threadCount)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                Spacer(minLength: 4)
                if needsAttention {
                    Circle()
                        .fill(Color.orange)
                        .frame(width: 7, height: 7)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(selected ? Color.accentColor.opacity(0.16) : Color.clear)
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - Overview Pane

    private func hubOverview(_ hub: Hub) -> some View {
        let spokes = resolvedSpokes(for: hub)
        let threads = allHubThreads(for: hub, spokes: spokes)
        let hubTasks = openDeskTasks(for: hub)
        let initiatives = hub.workInitiatives()

        return ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                factoryHeader(hub)
                spokesSection(hub, spokes: spokes)
                hubThreadsSection(hub, spokes: spokes, threads: threads)
                if !hubTasks.isEmpty {
                    deskTasksSection(hubTasks)
                }
                workShelfSection(hub, initiatives: initiatives)
            }
            .padding(24)
            .frame(maxWidth: 1080, alignment: .leading)
        }
    }

    private func factoryHeader(_ hub: Hub) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: hub.kind == .tagBacked ? "tag.circle.fill" : "circle.hexagongrid.fill")
                    .font(.system(size: 28))
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(hub.name)
                            .font(.title2.weight(.bold))
                        Text(hub.kind == .tagBacked
                             ? (hub.tagSlug.map { "Smart Hub · \(tagRegistry.tag(for: $0)?.name ?? $0) Kit" } ?? "Smart Hub")
                             : "Hub")
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(Color.accentColor.opacity(0.14)))
                            .foregroundStyle(Color.accentColor)
                    }
                    if !hub.trimmedSummary.isEmpty {
                        Text(hub.trimmedSummary)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    Text(hub.folder)
                        .font(.caption.monospaced())
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
                Button {
                    _ = model.newChat(in: hub)
                } label: {
                    Label("New Hub Thread", systemImage: "plus.bubble")
                }
                .buttonStyle(.borderedProminent)
            }

            HStack(spacing: 8) {
                Button {
                    hub.ensureFolderStructure()
                    NSWorkspace.shared.open(URL(fileURLWithPath: hub.contextFile))
                } label: {
                    Label("CONTEXT.md", systemImage: "doc.text")
                }
                if hub.kind == .vertical {
                    Button {
                        hub.ensureFolderStructure()
                        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: hub.brandDirectory)
                    } label: {
                        Label("brand/", systemImage: "paintpalette")
                    }
                }
                Button {
                    hub.ensureFolderStructure()
                    NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: hub.folder)
                } label: {
                    Label("Finder", systemImage: "folder")
                }
                Button {
                    toolsHub = hub
                } label: {
                    Label("Tools…", systemImage: "wrench.and.screwdriver")
                }
                Button {
                    isCreatingNew = false
                    editingHub = hub
                } label: {
                    Label("Edit", systemImage: "slider.horizontal.3")
                }
                Spacer()
                Button(role: .destructive) {
                    removingHub = hub
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
                .help("Remove \(hub.name) Hub")
            }
            .controlSize(.small)
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(Color.primary.opacity(0.04))
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.08), lineWidth: 1))
        )
    }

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

    private struct HubThreadEntry: Identifiable {
        var id: UUID { session.id }
        var session: ChatSession
        var sourceKey: String
        var sourceName: String
        var sourceIcon: String
        var summary: StudioSessionSummary
    }

    private func spokesSection(_ hub: Hub, spokes: [DisplaySpoke]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Spaces")
                    .font(.headline)
                Text("\(spokes.count)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.primary.opacity(0.07)))
                Spacer()
                if hub.kind == .vertical {
                    Button {
                        linkingHub = hub
                    } label: {
                        Label("Add Space", systemImage: "plus")
                    }
                    .controlSize(.small)
                }
            }

            if spokes.isEmpty {
                Text(hub.kind == .tagBacked
                     ? "No Spaces use the \(hub.tagSlug.flatMap { tagRegistry.tag(for: $0)?.name } ?? hub.tagSlug ?? "") Kit yet. Assign this Kit in Settings → Kits."
                     : "No Spaces added yet. Add existing Projects or Studios without moving their folders.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.03)))
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 250, maximum: 360), spacing: 12)], spacing: 12) {
                    ForEach(spokes) { spoke in
                        spokeCard(hub, spoke: spoke)
                    }
                }
            }
        }
    }

    private func spokeCard(_ hub: Hub, spoke: DisplaySpoke) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: spoke.kind == .studio ? "paintpalette" : "folder")
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 1) {
                    Text(spoke.name)
                        .font(.callout.weight(.semibold))
                        .lineLimit(1)
                    if let role = spoke.role, !role.isEmpty {
                        Text(role)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if hub.kind == .vertical, let raw = spoke.rawSpoke {
                    Button {
                        removeSpoke(raw, from: hub.id)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                    .help("Remove \(spoke.name) from this Hub")
                }
            }

            if !spoke.tags.isEmpty {
                HStack(spacing: 4) {
                    ForEach(spoke.tags.prefix(4), id: \.self) { slug in
                        Text(tagRegistry.tag(for: slug)?.name ?? slug)
                            .font(.caption2)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(Color.primary.opacity(0.07)))
                            .foregroundStyle(.secondary)
                    }
                }
            }

            HStack(spacing: 8) {
                Button("Open") {
                    openSpoke(spoke)
                }
                .controlSize(.small)
                Button("New Thread") {
                    startThreadInSpoke(spoke)
                }
                .controlSize(.small)
                Spacer()
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Color.primary.opacity(0.035))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.08), lineWidth: 1))
        )
    }

    private func hubThreadsSection(_ hub: Hub, spokes: [DisplaySpoke], threads: [HubThreadEntry]) -> some View {
        let countsByKey = Dictionary(grouping: threads, by: \.sourceKey).mapValues(\.count)
        let hubCount = countsByKey["hub"] ?? 0
        let activeFilterKey = (threadFilterKey == "all" || countsByKey[threadFilterKey] != nil) ? threadFilterKey : "all"
        let filtered = activeFilterKey == "all" ? threads : threads.filter { $0.sourceKey == activeFilterKey }
        let limit = 15
        let visible = showAllThreads ? filtered : Array(filtered.prefix(limit))

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Threads")
                    .font(.headline)
                Text("\(filtered.count)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.primary.opacity(0.07)))
                Spacer()
                Text("Hub threads save to this Hub")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }

            if !threads.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        threadFilterChip(key: "all", label: "All", icon: nil, count: threads.count, active: activeFilterKey == "all")
                        if hubCount > 0 {
                            threadFilterChip(key: "hub", label: "Hub", icon: "circle.hexagongrid", count: hubCount, active: activeFilterKey == "hub")
                        }
                        ForEach(spokes) { spoke in
                            if let count = countsByKey[spoke.id], count > 0 {
                                threadFilterChip(
                                    key: spoke.id,
                                    label: spoke.displayLabel,
                                    icon: spoke.kind == .studio ? "paintpalette" : "folder",
                                    count: count,
                                    active: activeFilterKey == spoke.id
                                )
                            }
                        }
                    }
                }
            }

            if filtered.isEmpty {
                Text("No active threads across this Hub or its Spaces yet. Start a Hub thread or open a Space to begin.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.03)))
            } else {
                VStack(spacing: 6) {
                    ForEach(visible) { entry in
                        Button {
                            model.selectedID = entry.session.id
                        } label: {
                            HStack(spacing: 10) {
                                Circle()
                                    .fill(entry.summary.status.color)
                                    .frame(width: 8, height: 8)
                                SessionProviderIcon(session: entry.session, size: 15)
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(entry.session.title)
                                            .font(.callout.weight(.medium))
                                            .lineLimit(1)
                                        HStack(spacing: 3) {
                                            Image(systemName: entry.sourceIcon)
                                                .font(.system(size: 9))
                                            Text(entry.sourceName)
                                                .font(.caption2)
                                        }
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 1.5)
                                        .background(Capsule().fill(entry.sourceKey == "hub" ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.07)))
                                        .foregroundStyle(entry.sourceKey == "hub" ? Color.accentColor : .secondary)
                                        if entry.summary.status == .needsYou || entry.summary.status == .working {
                                            Text(entry.summary.status.rawValue)
                                                .font(.caption2.weight(.medium))
                                                .foregroundStyle(entry.summary.status.color)
                                        }
                                    }
                                    Text(entry.summary.note)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer()
                                Text(entry.summary.lastActivity, style: .relative)
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(
                                RoundedRectangle(cornerRadius: 9)
                                    .fill(Color.primary.opacity(0.035))
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
                if filtered.count > limit {
                    Button(showAllThreads ? "Show fewer" : "Show all \(filtered.count) threads") {
                        showAllThreads.toggle()
                    }
                    .controlSize(.small)
                    .padding(.top, 2)
                }
            }
        }
    }

    private func threadFilterChip(key: String, label: String, icon: String?, count: Int, active: Bool) -> some View {
        Button {
            threadFilterKey = key
            showAllThreads = false
        } label: {
            HStack(spacing: 4) {
                if let icon {
                    Image(systemName: icon)
                        .font(.caption2)
                }
                Text(label)
                    .font(.caption.weight(active ? .semibold : .regular))
                Text("\(count)")
                    .font(.caption2.monospacedDigit())
                    .opacity(0.75)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(Capsule().fill(active ? Color.accentColor.opacity(0.2) : Color.primary.opacity(0.06)))
            .overlay(Capsule().strokeBorder(active ? Color.accentColor.opacity(0.55) : Color.primary.opacity(0.1), lineWidth: 1))
            .foregroundStyle(active ? Color.accentColor : .secondary)
        }
        .buttonStyle(.plain)
    }

    private func deskTasksSection(_ tasks: [Companion.DeskRequest]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Desk Tasks")
                    .font(.headline)
                Text("\(tasks.count)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.primary.opacity(0.07)))
                Spacer()
                Button("Open Desk") { model.showDesk() }
                    .controlSize(.small)
            }
            VStack(spacing: 6) {
                ForEach(tasks) { task in
                    HStack(spacing: 10) {
                        Image(systemName: "lamp.desk")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(task.text)
                            .font(.callout)
                            .lineLimit(1)
                        Spacer()
                        Button("Show on Desk") { model.showDesk() }
                            .controlSize(.small)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(RoundedRectangle(cornerRadius: 9).fill(Color.primary.opacity(0.035)))
                }
            }
        }
    }

    private func workShelfSection(_ hub: Hub, initiatives: [(name: String, path: String, modified: Date)]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Work")
                    .font(.headline)
                Spacer()
                Button {
                    creatingWorkFolderFor = hub
                } label: {
                    Label("New Folder", systemImage: "folder.badge.plus")
                }
                .controlSize(.small)
                Button("Reveal in Finder") {
                    hub.ensureFolderStructure()
                    NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: hub.workDirectory)
                }
                .controlSize(.small)
            }

            if initiatives.isEmpty {
                Text("No work folders yet. Shared files, campaigns, and nested folders live here.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.03)))
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 200, maximum: 300), spacing: 10)], spacing: 10) {
                    ForEach(initiatives, id: \.path) { item in
                        Button {
                            NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: item.path)
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "folder.fill")
                                    .foregroundStyle(Color.accentColor.opacity(0.85))
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(item.name)
                                        .font(.callout.weight(.medium))
                                        .lineLimit(1)
                                    Text(item.modified, style: .relative)
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                }
                                Spacer()
                            }
                            .padding(10)
                            .background(RoundedRectangle(cornerRadius: 9).fill(Color.primary.opacity(0.035)))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "circle.hexagongrid")
                .font(.system(size: 40))
                .foregroundStyle(.secondary)
            Text("No Hubs Yet")
                .font(.title3.weight(.semibold))
            Text("Group related Projects and Studios as Spaces under one Hub with shared brand docs and work folders—without moving any repos.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
            HStack(spacing: 10) {
                Button("Scan Hubs & Kits") { scanAndImportHubs() }
                Button("New Hub…") {
                    isCreatingNew = true
                    editingHub = Hub(name: "", kind: .vertical, folder: "")
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(32)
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

        // Disambiguate when a Hub links both a Project and a Studio with the same name (e.g. PlayCase Arcade).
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

    private func openDeskTasks(for hub: Hub) -> [Companion.DeskRequest] {
        (desk.snapshot?.incoming ?? []).filter { task in
            task.proposed?.kind == "hub" && task.proposed?.id == hub.id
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
        statusBanner = "Created work/\(cleaned)"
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
            statusBanner = "Imported \(added) Hub\(added == 1 ? "" : "s")."
        } else {
            statusBanner = "Hubs are up to date."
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
