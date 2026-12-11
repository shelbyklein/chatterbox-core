import AppKit
import SwiftUI

// MARK: - Shared Resource-First Scope Enablement Panel

/// Reusable "Enabled On" panel shared by Skills, MCP Servers, and Connectors.
/// Lets you toggle a single resource across All Sessions (Global), Playbooks, Agents,
/// Hubs, Spaces (folders), Standalone Projects, and individual Threads.
struct ScopeEnablementView: View {
    let sets: [String: ToolSet]
    let tagRegistry: ContextTagRegistry
    let isEffectiveOn: (_ scope: ToolScope, _ parentScopes: [ToolScope]) -> Bool
    let statusBadge: (_ scope: ToolScope, _ parentScopes: [ToolScope]) -> ScopeBadgeInfo?
    let onToggle: (_ scope: ToolScope, _ parentScopes: [ToolScope], _ newValue: Bool) -> Void

    @Environment(AppModel.self) private var model
    private var desk: DeskModel { .shared }
    @State private var scopeFilter = ""
    @State private var activeOnly = false
    @State private var expandedHubs: Set<UUID> = []
    @State private var showThreads = false

    struct ScopeBadgeInfo {
        let text: String
        let accent: Bool
    }

    private struct SpaceEntry: Identifiable {
        let name: String
        let folder: String
        let icon: String
        let parentScopes: [ToolScope]
        var id: String { folder }
    }

    private struct HubGroup: Identifiable {
        let hub: Hub
        let parentScopes: [ToolScope]
        let spaces: [SpaceEntry]
        var id: UUID { hub.id }
    }

    private var hubGroups: [HubGroup] {
        let icons = SpaceIcons.shared
        return model.activeHubs.map { hub in
            let hubParents: [ToolScope] = [.chatterbox] + (hub.tagSlug.map { [.tag($0)] } ?? [])
            var seen = Set<String>()
            let spaces: [SpaceEntry] = hub.spokes.compactMap { spoke in
                guard spoke.kind == .project else { return nil }
                let norm = spoke.normalizedTarget
                guard seen.insert(norm).inserted else { return nil }
                let key = SpaceIcons.key(studioID: nil, projectFolder: norm)
                let name = icons.name(forKey: key)
                    ?? spoke.trimmedLabel
                    ?? URL(fileURLWithPath: norm).lastPathComponent
                let icon = icons.symbol(forKey: key) ?? "folder"
                let spaceTags = tagRegistry.slugs(forProject: norm).filter { tagRegistry.tag(for: $0) != nil }.sorted()
                let parents: [ToolScope] = [.chatterbox] + spaceTags.map { .tag($0) } + [.hub(hub.id)]
                return SpaceEntry(name: name, folder: norm, icon: icon, parentScopes: parents)
            }
            return HubGroup(hub: hub, parentScopes: hubParents, spaces: spaces)
        }
    }

    private var hubOwnedFolders: Set<String> {
        Set(hubGroups.flatMap { $0.spaces.map(\.folder) })
    }

    private var standaloneProjects: [(name: String, folder: String, parentScopes: [ToolScope])] {
        let owned = hubOwnedFolders
        var byNorm: [String: (String, String)] = [:]
        for session in model.sidebarProjects {
            guard let folder = session.record.projectFolder else { continue }
            let norm = RuntimePaths.normalize(folder)
            guard !owned.contains(norm) else { continue }
            byNorm[norm] = (session.projectName, norm)
        }
        for key in sets.keys where key.hasPrefix("project:") {
            let folder = String(key.dropFirst("project:".count))
            let norm = RuntimePaths.normalize(folder)
            guard !owned.contains(norm), byNorm[norm] == nil, FileManager.default.fileExists(atPath: norm) else { continue }
            byNorm[norm] = (URL(fileURLWithPath: norm).lastPathComponent, norm)
        }
        return byNorm.values
            .sorted { $0.0.localizedCaseInsensitiveCompare($1.0) == .orderedAscending }
            .map { name, norm in
                let tags = tagRegistry.slugs(forProject: norm).filter { tagRegistry.tag(for: $0) != nil }.sorted()
                return (name, norm, [.chatterbox] + tags.map { .tag($0) })
            }
    }

    private var recentThreads: [ChatSession] {
        model.sessions
            .filter { $0.record.archivedAt == nil && $0.record.agentID == nil }
            .sorted { $0.record.updatedAt > $1.record.updatedAt }
    }

    private func matches(_ text: String) -> Bool {
        let q = scopeFilter.trimmingCharacters(in: .whitespacesAndNewlines)
        return q.isEmpty || text.localizedCaseInsensitiveContains(q)
    }

    private func passesActiveFilter(_ scope: ToolScope, parents: [ToolScope]) -> Bool {
        guard activeOnly else { return true }
        return isEffectiveOn(scope, parents)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Top filter bar
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("Filter Playbooks, Hubs, Spaces, Agents, Threads\u{2026}", text: $scopeFilter)
                        .textFieldStyle(.plain)
                        .font(.callout)
                    if !scopeFilter.isEmpty {
                        Button { scopeFilter = "" } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.06)))

                Button {
                    activeOnly.toggle()
                } label: {
                    Text("Enabled only")
                        .font(.caption.weight(activeOnly ? .semibold : .medium))
                        .foregroundStyle(activeOnly ? Color.white : .secondary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(Capsule().fill(activeOnly ? Color.accentColor : Color.primary.opacity(0.07)))
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 10)

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    // Global (All Sessions) master toggle
                    if matches("All Sessions Global Universal") {
                        globalCard
                    }

                    // Playbooks
                    let tags = tagRegistry.activeTags.filter {
                        matches($0.name) && passesActiveFilter(.tag($0.id), parents: [.chatterbox])
                    }
                    if !tags.isEmpty {
                        groupSection("Playbooks") {
                            ForEach(tags) { tag in
                                scopeRow(
                                    title: tag.name,
                                    subtitle: "#\(tag.id)",
                                    icon: "books.vertical",
                                    scope: .tag(tag.id),
                                    parents: [.chatterbox]
                                )
                            }
                        }
                    }

                    // Agents
                    let agents = desk.agents.filter {
                        matches($0.name) || matches($0.displayScopeLabel)
                    }.filter {
                        passesActiveFilter(.agent($0.id), parents: ToolScopes.agentParentScopes(for: $0))
                    }
                    if !agents.isEmpty {
                        groupSection("Agents") {
                            ForEach(agents) { agent in
                                let parents = ToolScopes.agentParentScopes(for: agent)
                                HStack(spacing: 10) {
                                    DeskAgentAvatar(agent: agent, size: 22)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(agent.name).font(.callout.weight(.medium))
                                        Text(agent.displayScopeLabel).font(.caption2).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if let badge = statusBadge(.agent(agent.id), parents) {
                                        pill(badge.text, accent: badge.accent)
                                    }
                                    Toggle("", isOn: Binding(
                                        get: { isEffectiveOn(.agent(agent.id), parents) },
                                        set: { onToggle(.agent(agent.id), parents, $0) }
                                    ))
                                    .labelsHidden()
                                    .toggleStyle(.switch)
                                    .controlSize(.small)
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                            }
                        }
                    }

                    // Hubs & Spaces (Folders)
                    let matchingHubs = hubGroups.filter { group in
                        let hubMatches = matches(group.hub.name) && passesActiveFilter(.hub(group.hub.id), parents: group.parentScopes)
                        let spaceMatches = group.spaces.contains { matches($0.name) && passesActiveFilter(.project($0.folder), parents: $0.parentScopes) }
                        return hubMatches || spaceMatches
                    }
                    if !matchingHubs.isEmpty {
                        groupSection("Hubs & Spaces") {
                            ForEach(matchingHubs) { group in
                                let hubScope = ToolScope.hub(group.hub.id)
                                let visibleSpaces = group.spaces.filter {
                                    (matches($0.name) || matches(group.hub.name))
                                        && passesActiveFilter(.project($0.folder), parents: $0.parentScopes)
                                }
                                let isExpanded = !scopeFilter.isEmpty || activeOnly || expandedHubs.contains(group.hub.id)
                                VStack(spacing: 0) {
                                    HStack(spacing: 8) {
                                        if !group.spaces.isEmpty {
                                            Button {
                                                if expandedHubs.contains(group.hub.id) {
                                                    expandedHubs.remove(group.hub.id)
                                                } else {
                                                    expandedHubs.insert(group.hub.id)
                                                }
                                            } label: {
                                                Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                                                    .font(.system(size: 10, weight: .semibold))
                                                    .foregroundStyle(.secondary)
                                                    .frame(width: 14, height: 14)
                                            }
                                            .buttonStyle(.plain)
                                        } else {
                                            Color.clear.frame(width: 14, height: 14)
                                        }
                                        Image(systemName: group.hub.kind == .tagBacked ? "books.vertical" : "atom")
                                            .font(.callout)
                                            .foregroundStyle(Color.accentColor)
                                            .frame(width: 18)
                                        VStack(alignment: .leading, spacing: 1) {
                                            Text(group.hub.name).font(.callout.weight(.medium))
                                            if !group.spaces.isEmpty {
                                                Text("\(group.spaces.count) space\(group.spaces.count == 1 ? "" : "s")")
                                                    .font(.caption2)
                                                    .foregroundStyle(.secondary)
                                            }
                                        }
                                        Spacer()
                                        if let badge = statusBadge(hubScope, group.parentScopes) {
                                            pill(badge.text, accent: badge.accent)
                                        }
                                        Toggle("", isOn: Binding(
                                            get: { isEffectiveOn(hubScope, group.parentScopes) },
                                            set: { onToggle(hubScope, group.parentScopes, $0) }
                                        ))
                                        .labelsHidden()
                                        .toggleStyle(.switch)
                                        .controlSize(.small)
                                    }
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 8)

                                    if isExpanded, !visibleSpaces.isEmpty {
                                        ForEach(visibleSpaces) { space in
                                            let spaceScope = ToolScope.project(space.folder)
                                            HStack(spacing: 8) {
                                                Image(systemName: space.icon)
                                                    .font(.caption)
                                                    .foregroundStyle(.secondary)
                                                    .frame(width: 16)
                                                Text(space.name)
                                                    .font(.callout)
                                                    .lineLimit(1)
                                                Spacer()
                                                if let badge = statusBadge(spaceScope, space.parentScopes) {
                                                    pill(badge.text, accent: badge.accent)
                                                }
                                                Toggle("", isOn: Binding(
                                                    get: { isEffectiveOn(spaceScope, space.parentScopes) },
                                                    set: { onToggle(spaceScope, space.parentScopes, $0) }
                                                ))
                                                .labelsHidden()
                                                .toggleStyle(.switch)
                                                .controlSize(.small)
                                            }
                                            .padding(.leading, 38)
                                            .padding(.trailing, 12)
                                            .padding(.vertical, 6)
                                            .background(Color.primary.opacity(0.02))
                                        }
                                    }
                                }
                            }
                        }
                    }

                    // Standalone Projects / Folders
                    let projects = standaloneProjects.filter {
                        matches($0.name) && passesActiveFilter(.project($0.folder), parents: $0.parentScopes)
                    }
                    if !projects.isEmpty {
                        groupSection("Standalone Folders") {
                            ForEach(projects, id: \.folder) { project in
                                scopeRow(
                                    title: project.name,
                                    subtitle: (project.folder as NSString).abbreviatingWithTildeInPath,
                                    icon: "folder",
                                    scope: .project(project.folder),
                                    parents: project.parentScopes
                                )
                            }
                        }
                    }

                    // Individual Threads (collapsible unless searching or expanded)
                    let matchingThreads = recentThreads.filter { session in
                        let parents = ToolScopes.scopes(for: session).filter { $0 != .chat(session.id) }
                        return matches(session.title) && passesActiveFilter(.chat(session.id), parents: parents)
                    }
                    if !matchingThreads.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Button {
                                    withAnimation(.easeOut(duration: 0.15)) { showThreads.toggle() }
                                } label: {
                                    HStack(spacing: 5) {
                                        Image(systemName: (showThreads || !scopeFilter.isEmpty) ? "chevron.down" : "chevron.right")
                                            .font(.caption2.weight(.semibold))
                                        Text("THREADS (\(matchingThreads.count))")
                                            .font(.caption2.weight(.semibold))
                                    }
                                    .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                Spacer()
                            }
                            if showThreads || !scopeFilter.isEmpty {
                                VStack(spacing: 0) {
                                    let visible = scopeFilter.isEmpty ? Array(matchingThreads.prefix(20)) : matchingThreads
                                    ForEach(Array(visible.enumerated()), id: \.element.id) { idx, session in
                                        let parents = ToolScopes.scopes(for: session).filter { $0 != .chat(session.id) }
                                        scopeRow(
                                            title: session.title,
                                            subtitle: nil,
                                            icon: "bubble.left",
                                            scope: .chat(session.id),
                                            parents: parents
                                        )
                                        if idx < visible.count - 1 { Divider().padding(.leading, 38) }
                                    }
                                }
                                .background(
                                    RoundedRectangle(cornerRadius: 10)
                                        .fill(Color.primary.opacity(0.04))
                                        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.08), lineWidth: 1))
                                )
                            }
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 20)
            }
        }
    }

    private var globalCard: some View {
        let on = isEffectiveOn(.chatterbox, [])
        return HStack(spacing: 12) {
            Image(systemName: "globe")
                .font(.title3)
                .foregroundStyle(on ? Color.accentColor : .secondary)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text("All Sessions (Global)")
                    .font(.callout.weight(.semibold))
                Text(on ? "Enabled everywhere by default. Turn off individual Hubs, Spaces, or Agents below if needed."
                        : "Off globally. Turn on only the specific Playbooks, Hubs, Spaces, Agents, or Threads below.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Toggle("", isOn: Binding(
                get: { on },
                set: { onToggle(.chatterbox, [], $0) }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(on ? Color.accentColor.opacity(0.10) : Color.primary.opacity(0.04))
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(on ? Color.accentColor.opacity(0.35) : Color.primary.opacity(0.08), lineWidth: 1)
                )
        )
    }

    private func groupSection<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
            VStack(spacing: 0) {
                content()
            }
            .background(
                RoundedRectangle(cornerRadius: 10)
                    .fill(Color.primary.opacity(0.04))
                    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.08), lineWidth: 1))
            )
        }
    }

    private func scopeRow(title: String, subtitle: String?, icon: String, scope: ToolScope, parents: [ToolScope]) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.callout).lineLimit(1)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle).font(.caption2).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
            }
            Spacer()
            if let badge = statusBadge(scope, parents) {
                pill(badge.text, accent: badge.accent)
            }
            Toggle("", isOn: Binding(
                get: { isEffectiveOn(scope, parents) },
                set: { onToggle(scope, parents, $0) }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
    }

    private func pill(_ text: String, accent: Bool) -> some View {
        Text(text)
            .font(.caption2.weight(.medium))
            .foregroundStyle(accent ? Color.accentColor : .secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(accent ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.07)))
    }
}

// MARK: - Settings → MCP Servers (Flat Repository + Scopes Panel)

struct MCPServersSettingsView: View {
    @Environment(AppModel.self) private var model
    private var desk: DeskModel { .shared }

    @State private var sets: [String: ToolSet] = [:]
    @State private var tagRegistry = ContextTags.load()
    @State private var externalServers: [DiscoveredTool] = []
    @State private var searchText = ""
    @State private var filter: ServerFilter = .all
    @State private var selectedID: String?
    @State private var editingServer: ToolServer?
    @State private var isCreatingNew = false
    @State private var deletingName: String?
    @State private var problem: String?

    private enum ServerFilter: String, CaseIterable {
        case all = "All"
        case local = "Local"
        case remote = "Remote"
        case global = "Global"
    }

    /// Unified repository entry for an MCP server (either Chatterbox-managed or discovered externally).
    private struct RepoServer: Identifiable, Hashable {
        let id: String // ToolKey.server(...) or canonical name
        let name: String
        let offKey: String
        let detail: String
        let isRemote: Bool
        let agents: [Backend]
        let managed: ToolServer? // non-nil when managed in ToolScopes.json
        let external: DiscoveredTool? // non-nil when discovered in ~/.claude.json / ~/.codex / ~/.gemini
    }

    private var repository: [RepoServer] {
        var managedByName: [String: ToolServer] = [:]
        // Prefer chatterbox-level definition if present, then any other scope's definition.
        if let globalServers = sets[ToolScope.chatterbox.key]?.servers {
            for s in globalServers { managedByName[s.name] = s }
        }
        for (_, set) in sets.sorted(by: { $0.key < $1.key }) {
            for s in set.servers where managedByName[s.name] == nil {
                managedByName[s.name] = s
            }
        }

        var result: [RepoServer] = []
        var seenNames = Set<String>()

        for name in managedByName.keys.sorted(by: { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }) {
            guard let server = managedByName[name] else { continue }
            seenNames.insert(name.lowercased())
            let detail = server.kind == .url ? server.url : ([server.command] + server.args).joined(separator: " ")
            result.append(RepoServer(
                id: "managed:\(name)",
                name: name,
                offKey: ToolKey.server(name),
                detail: detail,
                isRemote: server.kind == .url,
                agents: server.agents,
                managed: server,
                external: nil
            ))
        }

        for item in externalServers where item.kind == .server {
            if seenNames.contains(item.name.lowercased()) { continue }
            seenNames.insert(item.name.lowercased())
            result.append(RepoServer(
                id: "external:\(item.offKey)",
                name: item.name,
                offKey: item.offKey,
                detail: item.detail,
                isRemote: item.detail.hasPrefix("http"),
                agents: item.agents,
                managed: nil,
                external: item
            ))
        }

        return result.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private var filteredRepo: [RepoServer] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        return repository.filter { entry in
            switch filter {
            case .all: break
            case .local: if entry.isRemote { return false }
            case .remote: if !entry.isRemote { return false }
            case .global: if !isEffectiveOn(entry, scope: .chatterbox, parents: []) { return false }
            }
            guard !q.isEmpty else { return true }
            return entry.name.localizedCaseInsensitiveContains(q) || entry.detail.localizedCaseInsensitiveContains(q)
        }
    }

    private var currentServer: RepoServer? {
        if let selectedID, let hit = filteredRepo.first(where: { $0.id == selectedID }) { return hit }
        if let selectedID, let hit = repository.first(where: { $0.id == selectedID }) { return hit }
        return filteredRepo.first
    }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            Divider()
            if let problem {
                HStack {
                    Text(problem).font(.caption).foregroundStyle(.orange)
                    Spacer()
                    Button { self.problem = nil } label: { Image(systemName: "xmark").font(.caption2) }.buttonStyle(.plain)
                }
                .padding(.horizontal, 28)
                .padding(.vertical, 6)
                .background(Color.orange.opacity(0.1))
            }
            HStack(spacing: 0) {
                repoSidebar
                    .frame(width: 280)
                Divider()
                if let server = currentServer {
                    detailPane(server)
                } else {
                    emptyPane
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .task { reload() }
        .sheet(item: $editingServer) { server in
            ToolServerEditor(server: server, isNew: isCreatingNew) { saved in
                saveServerDefinition(saved, isNew: isCreatingNew)
            } onDelete: {
                deleteManagedServer(named: server.name)
            }
        }
        .alert("Delete \u{201C}\(deletingName ?? "")\u{201D}?", isPresented: Binding(
            get: { deletingName != nil },
            set: { if !$0 { deletingName = nil } }
        )) {
            Button("Delete", role: .destructive) {
                if let name = deletingName { deleteManagedServer(named: name) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Removes this MCP server from Chatterbox across all scopes.")
        }
    }

    private var topBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").font(.caption).foregroundStyle(.secondary)
                TextField("Search \(repository.count) MCP servers\u{2026}", text: $searchText)
                    .textFieldStyle(.plain)
                    .font(.callout)
                if !searchText.isEmpty {
                    Button { searchText = "" } label: {
                        Image(systemName: "xmark.circle.fill").font(.caption).foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.06)))
            .frame(maxWidth: 260)

            HStack(spacing: 5) {
                ForEach(ServerFilter.allCases, id: \.self) { f in
                    Button { filter = f } label: {
                        Text(f.rawValue)
                            .font(.caption.weight(filter == f ? .semibold : .medium))
                            .foregroundStyle(filter == f ? Color.white : .primary)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(Capsule().fill(filter == f ? Color.accentColor : Color.primary.opacity(0.07)))
                    }
                    .buttonStyle(.plain)
                }
            }

            Spacer()

            Menu {
                Button("Add Local Command Server\u{2026}") {
                    isCreatingNew = true
                    editingServer = ToolServer(name: "", kind: .command)
                }
                Button("Add Remote URL Server\u{2026}") {
                    isCreatingNew = true
                    editingServer = ToolServer(name: "", kind: .url)
                }
            } label: {
                Label("Add Server", systemImage: "plus")
            }
            .menuStyle(.borderedButton)
            .fixedSize()
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 10)
    }

    private var repoSidebar: some View {
        ScrollView {
            LazyVStack(spacing: 3) {
                ForEach(filteredRepo) { entry in
                    let isSelected = currentServer?.id == entry.id
                    let globalOn = isEffectiveOn(entry, scope: .chatterbox, parents: [])
                    let scopedCount = explicitScopeCount(entry)
                    Button { selectedID = entry.id } label: {
                        HStack(spacing: 8) {
                            Image(systemName: entry.isRemote ? "globe" : "terminal")
                                .font(.caption)
                                .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                                .frame(width: 16)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(entry.name)
                                    .font(.callout.weight(isSelected ? .semibold : .medium))
                                    .lineLimit(1)
                                Text(entry.managed != nil ? "Chatterbox" : "From \(entry.external?.source.rawValue ?? "CLI")")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 4)
                            if globalOn {
                                Text("Global")
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(Color.accentColor)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Capsule().fill(Color.accentColor.opacity(0.14)))
                            } else if scopedCount > 0 {
                                Text("\(scopedCount)")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Capsule().fill(Color.primary.opacity(0.08)))
                            } else {
                                Text("Off")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: 7)
                                .fill(isSelected ? Color.accentColor.opacity(0.16) : Color.clear)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(10)
        }
    }

    private func detailPane(_ entry: RepoServer) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(entry.name).font(.title3.weight(.semibold))
                        HStack(spacing: 3) {
                            ForEach(entry.agents) { agent in
                                Image(agent.iconName).resizable().scaledToFit().frame(width: 13, height: 13)
                                    .foregroundStyle(.secondary)
                                    .help(agent.label)
                            }
                        }
                        Text(entry.managed != nil ? "Managed in Chatterbox" : "From \(entry.external?.source.rawValue ?? "CLI") config")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(Color.primary.opacity(0.07)))
                    }
                    Text(entry.detail)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .textSelection(.enabled)
                }
                Spacer()
                if let managed = entry.managed {
                    Button("Edit") {
                        isCreatingNew = false
                        editingServer = managed
                    }
                    Button(role: .destructive) {
                        deletingName = managed.name
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.borderless)
                    .help("Delete server")
                } else if let importable = entry.external?.importable {
                    Button("Import to Chatterbox") {
                        var copy = importable
                        copy.id = UUID()
                        isCreatingNew = true
                        editingServer = copy
                    }
                    .help("Copy into Chatterbox so you can share it across Claude, Codex, and Gemini.")
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)

            Divider()

            if entry.external?.enabledThere == false {
                Text("This server is switched off in its own CLI config file. Enable it there or click Import to Chatterbox to manage it here.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(20)
                Spacer()
            } else {
                ScopeEnablementView(
                    sets: sets,
                    tagRegistry: tagRegistry,
                    isEffectiveOn: { scope, parents in isEffectiveOn(entry, scope: scope, parents: parents) },
                    statusBadge: { scope, parents in statusBadge(entry, scope: scope, parents: parents) },
                    onToggle: { scope, parents, on in toggle(entry, scope: scope, parents: parents, on: on) }
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private var emptyPane: some View {
        VStack(spacing: 10) {
            Image(systemName: "wrench.and.screwdriver")
                .font(.system(size: 30))
                .foregroundStyle(.secondary)
            Text("No MCP servers found").font(.headline)
            Text("Add a local or remote MCP server to enable it across your Playbooks, Hubs, Spaces, and Agents.")
                .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 380)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Server Scope Logic

    private func isEffectiveOn(_ entry: RepoServer, scope: ToolScope, parents: [ToolScope]) -> Bool {
        let chain = parents + [scope]
        let eff = ToolScopes.effective(chain, sets: sets)
        if entry.managed != nil {
            return eff.servers.contains { $0.name == entry.name }
        } else {
            return (entry.external?.enabledThere ?? true) && !eff.isOff(entry.offKey)
        }
    }

    private func statusBadge(_ entry: RepoServer, scope: ToolScope, parents: [ToolScope]) -> ScopeEnablementView.ScopeBadgeInfo? {
        guard !parents.isEmpty else { return nil }
        let parentEff = ToolScopes.effective(parents, sets: sets)
        let parentOn: Bool = entry.managed != nil
            ? parentEff.servers.contains { $0.name == entry.name }
            : !parentEff.isOff(entry.offKey)
        let hereOn = isEffectiveOn(entry, scope: scope, parents: parents)
        if parentOn && hereOn { return .init(text: "Inherited", accent: false) }
        if parentOn && !hereOn { return .init(text: "Blocked here", accent: false) }
        if !parentOn && hereOn { return .init(text: "Enabled here", accent: true) }
        return nil
    }

    private func explicitScopeCount(_ entry: RepoServer) -> Int {
        var count = 0
        for (key, set) in sets where key != ToolScope.chatterbox.key {
            if entry.managed != nil {
                if set.servers.contains(where: { $0.name == entry.name && $0.enabled }) { count += 1 }
            } else {
                if set.on.contains(entry.offKey) { count += 1 }
            }
        }
        return count
    }

    private func toggle(_ entry: RepoServer, scope: ToolScope, parents: [ToolScope], on: Bool) {
        var next = sets
        var set = next[scope.key] ?? ToolSet()
        let key = entry.offKey
        if let managed = entry.managed {
            let parentEff = parents.isEmpty ? EffectiveTools() : ToolScopes.effective(parents, sets: sets)
            let parentOn = parentEff.servers.contains { $0.name == managed.name }
            if on {
                set.off.removeAll { $0 == key }
                if !parentOn {
                    var copy = managed
                    copy.enabled = true
                    if let idx = set.servers.firstIndex(where: { $0.name == managed.name }) {
                        set.servers[idx] = copy
                    } else {
                        set.servers.append(copy)
                    }
                } else {
                    set.on.removeAll { $0 == key }
                }
            } else {
                if scope == .chatterbox {
                    // Keep the definition persisted in chatterbox with enabled=false if no other scope holds it.
                    let keptElsewhere = next.contains { k, v in k != ToolScope.chatterbox.key && v.servers.contains { $0.name == managed.name } }
                    if keptElsewhere {
                        set.servers.removeAll { $0.name == managed.name }
                    } else if let idx = set.servers.firstIndex(where: { $0.name == managed.name }) {
                        set.servers[idx].enabled = false
                    }
                } else if parentOn {
                    set.servers.removeAll { $0.name == managed.name }
                    set.on.removeAll { $0 == key }
                    if !set.off.contains(key) { set.off.append(key) }
                } else {
                    set.servers.removeAll { $0.name == managed.name }
                    set.off.removeAll { $0 == key }
                }
            }
        } else {
            // External CLI server: default ON unless in `off`.
            let parentEff = parents.isEmpty ? EffectiveTools() : ToolScopes.effective(parents, sets: sets)
            let parentBlocked = parentEff.isOff(key)
            if parentBlocked {
                set.off.removeAll { $0 == key }
                if on {
                    if !set.on.contains(key) { set.on.append(key) }
                } else {
                    set.on.removeAll { $0 == key }
                }
            } else {
                set.on.removeAll { $0 == key }
                if on {
                    set.off.removeAll { $0 == key }
                } else if !set.off.contains(key) {
                    set.off.append(key)
                }
            }
        }
        next[scope.key] = set
        persist(next)
    }

    private func saveServerDefinition(_ saved: ToolServer, isNew: Bool) {
        var next = sets
        if isNew {
            var globalSet = next[ToolScope.chatterbox.key] ?? ToolSet()
            globalSet.servers.removeAll { $0.name == saved.name }
            globalSet.servers.append(saved)
            globalSet.off.removeAll { $0 == ToolKey.server(saved.name) }
            next[ToolScope.chatterbox.key] = globalSet
        } else {
            for k in Array(next.keys) {
                if let idx = next[k]?.servers.firstIndex(where: { $0.name == saved.name || $0.id == saved.id }) {
                    let wasEnabled = next[k]?.servers[idx].enabled ?? true
                    var updated = saved
                    updated.enabled = wasEnabled
                    next[k]?.servers[idx] = updated
                }
            }
        }
        persist(next)
        selectedID = "managed:\(saved.name)"
    }

    private func deleteManagedServer(named name: String) {
        var next = sets
        let key = ToolKey.server(name)
        for k in Array(next.keys) {
            next[k]?.servers.removeAll { $0.name == name }
            next[k]?.off.removeAll { $0 == key }
            next[k]?.on.removeAll { $0 == key }
        }
        persist(next)
    }

    private func persist(_ next: [String: ToolSet]) {
        do {
            try ToolScopes.save(next)
            sets = ToolScopes.load()
            problem = nil
        } catch {
            problem = "Couldn't save: \(error.localizedDescription)"
        }
    }

    private func reload() {
        sets = ToolScopes.load()
        tagRegistry = ContextTags.load()
        if desk.agents.isEmpty { desk.refresh() }
        Task.detached(priority: .userInitiated) {
            let found = ToolDiscovery.discover(projectFolder: nil).filter { $0.kind == .server }
            await MainActor.run { externalServers = found }
        }
    }
}

// MARK: - Settings → Connectors (Flat Repository + Scopes Panel)

struct ConnectorsSettingsView: View {
    @Environment(AppModel.self) private var model
    private var desk: DeskModel { .shared }

    @State private var sets: [String: ToolSet] = [:]
    @State private var tagRegistry = ContextTags.load()
    @State private var connectors: [DiscoveredTool] = []
    @State private var searchText = ""
    @State private var filter: ConnectorFilter = .all
    @State private var selectedID: String?
    @State private var problem: String?

    private enum ConnectorFilter: String, CaseIterable {
        case all = "All"
        case claude = "claude.ai"
        case chatgpt = "ChatGPT"
        case active = "Active"
    }

    private var filteredConnectors: [DiscoveredTool] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        return connectors.filter { item in
            switch filter {
            case .all: break
            case .claude: if item.source != .claude { return false }
            case .chatgpt: if item.source != .codex { return false }
            case .active:
                if !isEffectiveOn(item, scope: .chatterbox, parents: []) && explicitEnabledCount(item) == 0 { return false }
            }
            guard !q.isEmpty else { return true }
            return item.name.localizedCaseInsensitiveContains(q) || item.detail.localizedCaseInsensitiveContains(q)
        }
    }

    private var currentConnector: DiscoveredTool? {
        if let selectedID, let hit = filteredConnectors.first(where: { $0.id == selectedID }) { return hit }
        if let selectedID, let hit = connectors.first(where: { $0.id == selectedID }) { return hit }
        return filteredConnectors.first
    }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            Divider()
            if let problem {
                HStack {
                    Text(problem).font(.caption).foregroundStyle(.orange)
                    Spacer()
                    Button { self.problem = nil } label: { Image(systemName: "xmark").font(.caption2) }.buttonStyle(.plain)
                }
                .padding(.horizontal, 28)
                .padding(.vertical, 6)
                .background(Color.orange.opacity(0.1))
            }
            HStack(spacing: 0) {
                sidebar
                    .frame(width: 280)
                Divider()
                if let item = currentConnector {
                    detailPane(item)
                } else {
                    VStack(spacing: 8) {
                        Image(systemName: "link.circle").font(.system(size: 30)).foregroundStyle(.secondary)
                        Text("No account connectors discovered yet").font(.headline)
                        Text("Connect accounts on claude.ai or chatgpt.com and start a Claude or Codex chat — they appear here automatically.")
                            .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 400)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .task { reload() }
    }

    private var topBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").font(.caption).foregroundStyle(.secondary)
                TextField("Search \(connectors.count) connectors\u{2026}", text: $searchText)
                    .textFieldStyle(.plain)
                    .font(.callout)
                if !searchText.isEmpty {
                    Button { searchText = "" } label: {
                        Image(systemName: "xmark.circle.fill").font(.caption).foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.06)))
            .frame(maxWidth: 260)

            HStack(spacing: 5) {
                ForEach(ConnectorFilter.allCases, id: \.self) { f in
                    Button { filter = f } label: {
                        Text(f.rawValue)
                            .font(.caption.weight(filter == f ? .semibold : .medium))
                            .foregroundStyle(filter == f ? Color.white : .primary)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(Capsule().fill(filter == f ? Color.accentColor : Color.primary.opacity(0.07)))
                    }
                    .buttonStyle(.plain)
                }
            }

            Spacer()
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 10)
    }

    private var sidebar: some View {
        ScrollView {
            LazyVStack(spacing: 3) {
                ForEach(filteredConnectors) { item in
                    let isSelected = currentConnector?.id == item.id
                    let globalOn = isEffectiveOn(item, scope: .chatterbox, parents: [])
                    let scopedCount = explicitEnabledCount(item)
                    Button { selectedID = item.id } label: {
                        HStack(spacing: 8) {
                            if let first = item.agents.first {
                                Image(first.iconName).resizable().scaledToFit().frame(width: 14, height: 14)
                                    .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.name)
                                    .font(.callout.weight(isSelected ? .semibold : .medium))
                                    .lineLimit(1)
                                Text(item.source == .codex ? "ChatGPT" : "claude.ai")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 4)
                            if globalOn {
                                Text("Global")
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(Color.accentColor)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Capsule().fill(Color.accentColor.opacity(0.14)))
                            } else if scopedCount > 0 {
                                Text("\(scopedCount)")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Capsule().fill(Color.primary.opacity(0.08)))
                            } else {
                                Text("Off")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: 7)
                                .fill(isSelected ? Color.accentColor.opacity(0.16) : Color.clear)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(10)
        }
    }

    private func detailPane(_ item: DiscoveredTool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(item.name).font(.title3.weight(.semibold))
                    Text(item.source == .codex ? "ChatGPT" : "claude.ai")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.primary.opacity(0.07)))
                }
                Text("Connected via your \(item.source == .codex ? "ChatGPT" : "claude.ai") account. Choose which Playbooks, Hubs, Spaces, Agents, or Threads are allowed to use \(item.name).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)

            Divider()

            ScopeEnablementView(
                sets: sets,
                tagRegistry: tagRegistry,
                isEffectiveOn: { scope, parents in isEffectiveOn(item, scope: scope, parents: parents) },
                statusBadge: { scope, parents in statusBadge(item, scope: scope, parents: parents) },
                onToggle: { scope, parents, on in toggle(item, scope: scope, parents: parents, on: on) }
            )
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private func isEffectiveOn(_ item: DiscoveredTool, scope: ToolScope, parents: [ToolScope]) -> Bool {
        let eff = ToolScopes.effective(parents + [scope], sets: sets)
        return !eff.isOff(item.offKey)
    }

    private func statusBadge(_ item: DiscoveredTool, scope: ToolScope, parents: [ToolScope]) -> ScopeEnablementView.ScopeBadgeInfo? {
        guard !parents.isEmpty else { return nil }
        let parentOn = !ToolScopes.effective(parents, sets: sets).isOff(item.offKey)
        let hereOn = isEffectiveOn(item, scope: scope, parents: parents)
        if parentOn && hereOn { return .init(text: "Inherited", accent: false) }
        if parentOn && !hereOn { return .init(text: "Blocked here", accent: false) }
        if !parentOn && hereOn { return .init(text: "Allowed here", accent: true) }
        return nil
    }

    private func explicitEnabledCount(_ item: DiscoveredTool) -> Int {
        sets.filter { $0.key != ToolScope.chatterbox.key && $0.value.on.contains(item.offKey) }.count
    }

    private func toggle(_ item: DiscoveredTool, scope: ToolScope, parents: [ToolScope], on: Bool) {
        var next = sets
        var set = next[scope.key] ?? ToolSet()
        let key = item.offKey
        let parentBlocked = !parents.isEmpty && ToolScopes.effective(parents, sets: sets).isOff(key)
        if parentBlocked {
            set.off.removeAll { $0 == key }
            if on {
                if !set.on.contains(key) { set.on.append(key) }
            } else {
                set.on.removeAll { $0 == key }
            }
        } else {
            set.on.removeAll { $0 == key }
            if on {
                set.off.removeAll { $0 == key }
            } else if !set.off.contains(key) {
                set.off.append(key)
            }
        }
        next[scope.key] = set
        do {
            try ToolScopes.save(next)
            sets = ToolScopes.load()
            problem = nil
        } catch {
            problem = "Couldn't save: \(error.localizedDescription)"
        }
    }

    private func reload() {
        sets = ToolScopes.load()
        tagRegistry = ContextTags.load()
        if desk.agents.isEmpty { desk.refresh() }
        connectors = ToolDiscovery.connectors()
    }
}
