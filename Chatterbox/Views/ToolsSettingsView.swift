import AppKit
import SwiftUI

/// Settings → Tools: inspect and confirm what every segment (All Sessions, Agents, Studios,
/// Projects, and Chats) actually receives across Claude, Codex, and Gemini, and edit its
/// MCP servers, connectors, and skill packs in place.
struct ToolsSettingsView: View {
    @AppStorage("toolsSettingsScope") private var scopeName = "chatterbox"
    @Environment(AppModel.self) private var model
    private var agentModel: AgentModel { .shared }
    @State private var searchText = ""
    @State private var savedSets: [String: ToolSet] = [:]

    private struct Segment: Identifiable, Hashable {
        var scope: ToolScope
        var title: String
        var subtitle: String?
        var folder: String?
        var parentScopes: [ToolScope]
        var icon: String
        var agent: Companion.Agent?
        var id: String { scope.key }
    }

    private var studios: [Studio] { model.activeStudios }
    private var agents: [Companion.Agent] { agentModel.agents }
    @State private var tagRegistry = ContextTags.load()

    private var projectItems: [(name: String, folder: String)] {
        var byNorm: [String: (String, String)] = [:]
        for session in model.sidebarProjects {
            guard let folder = session.record.projectFolder else { continue }
            let norm = RuntimePaths.normalize(folder)
            byNorm[norm] = (session.projectName, norm)
        }
        for key in savedSets.keys where key.hasPrefix("project:") {
            let folder = String(key.dropFirst("project:".count))
            let norm = RuntimePaths.normalize(folder)
            if byNorm[norm] == nil, FileManager.default.fileExists(atPath: norm) {
                byNorm[norm] = (URL(fileURLWithPath: norm).lastPathComponent, norm)
            }
        }
        return byNorm.values.sorted { $0.0.localizedCaseInsensitiveCompare($1.0) == .orderedAscending }
    }

    private var standaloneChats: [ChatSession] {
        model.sidebarChats.filter { $0.record.studioID == nil && ToolScopes.projectFolder(of: $0) == nil && $0.record.agentID == nil }
    }

    private var allSegments: [Segment] {
        var list: [Segment] = [
            Segment(scope: .chatterbox, title: "All Sessions", subtitle: "Universal baseline", folder: nil, parentScopes: [], icon: "globe")
        ]
        for tag in tagRegistry.activeTags {
            list.append(Segment(
                scope: .tag(tag.id),
                title: tag.name,
                subtitle: "Playbook",
                folder: tag.folder,
                parentScopes: [.chatterbox],
                icon: "books.vertical"
            ))
        }
        for hub in model.activeHubs {
            let hubParents: [ToolScope] = [.chatterbox] + (hub.tagSlug.map { [.tag($0)] } ?? [])
            list.append(Segment(
                scope: .hub(hub.id),
                title: hub.name,
                subtitle: hub.kind == .tagBacked ? "By Playbook" : "Hub",
                folder: hub.folder,
                parentScopes: hubParents,
                icon: hub.kind == .tagBacked ? "books.vertical" : "atom"
            ))
        }
        for agent in agents {
            let folder: String?
            if let primary = agent.primaryScope {
                if primary.kind == "studio", let sid = primary.scopeID, let id = UUID(uuidString: sid) {
                    folder = model.studio(id)?.folder
                } else if primary.kind == "project", let path = primary.scopeID, !path.isEmpty {
                    folder = path
                } else {
                    folder = nil
                }
            } else {
                folder = nil
            }
            list.append(Segment(
                scope: .agent(agent.id),
                title: agent.name,
                subtitle: agent.displayScopeLabel,
                folder: folder,
                parentScopes: ToolScopes.agentParentScopes(for: agent),
                icon: "person.crop.circle",
                agent: agent
            ))
        }
        for studio in studios {
            let studioTags = (studio.tags ?? []).map(ContextTag.normalizeSlug).filter { tagRegistry.tag(for: $0) != nil }.sorted()
            let studioHubs = model.activeHubs.filter { $0.matches(studio: studio, projectFolder: nil, tagRegistry: tagRegistry) }.map { ToolScope.hub($0.id) }
            list.append(Segment(
                scope: .studio(studio.id),
                title: studio.name,
                subtitle: nil,
                folder: studio.folder,
                parentScopes: [.chatterbox] + studioTags.map { .tag($0) } + studioHubs,
                icon: "paintpalette"
            ))
        }
        for project in projectItems {
            let projectTags = tagRegistry.slugs(forProject: project.folder).filter { tagRegistry.tag(for: $0) != nil }.sorted()
            let projectHubs = model.activeHubs.filter { $0.matches(studio: nil, projectFolder: project.folder, tagRegistry: tagRegistry) }.map { ToolScope.hub($0.id) }
            list.append(Segment(
                scope: .project(project.folder),
                title: project.name,
                subtitle: nil,
                folder: project.folder,
                parentScopes: [.chatterbox] + projectTags.map { .tag($0) } + projectHubs,
                icon: "folder"
            ))
        }
        list.append(Segment(
            scope: .chats,
            title: "All Standalone Chats",
            subtitle: "Shared by general chats",
            folder: nil,
            parentScopes: [.chatterbox],
            icon: "bubble.left.and.bubble.right"
        ))
        for chat in standaloneChats {
            list.append(Segment(
                scope: .chat(chat.id),
                title: chat.title,
                subtitle: nil,
                folder: chat.record.boundFolder,
                parentScopes: [.chatterbox, .chats],
                icon: "bubble.left"
            ))
        }
        return list
    }

    private func matches(_ text: String, subtitle: String? = nil) -> Bool {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return true }
        if text.localizedCaseInsensitiveContains(q) { return true }
        if let subtitle, subtitle.localizedCaseInsensitiveContains(q) { return true }
        return false
    }

    private func hasCustomConfig(_ scope: ToolScope) -> Bool {
        guard let set = savedSets[scope.key] else { return false }
        return !set.isEmpty
    }

    var body: some View {
        let segments = allSegments
        let current = segments.first(where: { $0.scope.key == scopeName }) ?? segments[0]
        HStack(spacing: 0) {
            segmentSidebar(segments: segments, selectedKey: current.scope.key)
                .frame(width: 215)
            Divider()
            ToolsPanel(
                scope: current.scope,
                title: current.title,
                projectFolder: current.folder,
                parentScopes: current.parentScopes,
                onSetsChanged: { savedSets = $0 }
            )
            .id(current.scope.key)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .task {
            savedSets = ToolScopes.load()
            tagRegistry = ContextTags.load()
            if agentModel.agents.isEmpty { agentModel.refresh() }
        }
    }

    private func segmentSidebar(segments: [Segment], selectedKey: String) -> some View {
        var tagSegs: [Segment] = []
        var hubSegs: [Segment] = []
        var agentSegs: [Segment] = []
        var studioSegs: [Segment] = []
        var projectSegs: [Segment] = []
        var chatSegs: [Segment] = []
        for seg in segments {
            switch seg.scope {
            case .tag:
                if matches(seg.title, subtitle: seg.subtitle) { tagSegs.append(seg) }
            case .hub:
                if matches(seg.title, subtitle: seg.subtitle) { hubSegs.append(seg) }
            case .agent:
                if matches(seg.title, subtitle: seg.subtitle) { agentSegs.append(seg) }
            case .studio:
                if matches(seg.title) { studioSegs.append(seg) }
            case .project:
                if matches(seg.title) { projectSegs.append(seg) }
            case .chats:
                if matches(seg.title, subtitle: seg.subtitle) { chatSegs.append(seg) }
            case .chat:
                if matches(seg.title) { chatSegs.append(seg) }
            default:
                break
            }
        }
        let visibleChatSegs = searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? Array(chatSegs.prefix(26)) : chatSegs

        return VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").font(.caption).foregroundStyle(.secondary)
                TextField("Filter segments…", text: $searchText)
                    .textFieldStyle(.plain)
                    .font(.callout)
                if !searchText.isEmpty {
                    Button { searchText = "" } label: {
                        Image(systemName: "xmark.circle.fill").font(.caption).foregroundStyle(.secondary)
                    }.buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 8).padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.06)))
            .padding(.horizontal, 10).padding(.top, 10).padding(.bottom, 8)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if matches("All Sessions", subtitle: "Universal Chatterbox") {
                        sectionHeader("Universal")
                        segmentRow(segments[0], selected: selectedKey == segments[0].scope.key)
                    }
                    if !tagSegs.isEmpty {
                        sectionHeader("Playbooks")
                        ForEach(tagSegs) { seg in
                            segmentRow(seg, selected: selectedKey == seg.scope.key)
                        }
                    }
                    if !hubSegs.isEmpty {
                        sectionHeader("Hubs")
                        ForEach(hubSegs) { seg in
                            segmentRow(seg, selected: selectedKey == seg.scope.key)
                        }
                    }
                    if !agentSegs.isEmpty {
                        sectionHeader("Agents")
                        ForEach(agentSegs) { seg in
                            segmentRow(seg, selected: selectedKey == seg.scope.key)
                        }
                    }
                    if !studioSegs.isEmpty {
                        sectionHeader("Studios")
                        ForEach(studioSegs) { seg in
                            segmentRow(seg, selected: selectedKey == seg.scope.key)
                        }
                    }
                    if !projectSegs.isEmpty {
                        sectionHeader("Projects")
                        ForEach(projectSegs) { seg in
                            segmentRow(seg, selected: selectedKey == seg.scope.key)
                        }
                    }
                    if !visibleChatSegs.isEmpty {
                        sectionHeader("Chats")
                        ForEach(visibleChatSegs) { seg in
                            segmentRow(seg, selected: selectedKey == seg.scope.key)
                        }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 12)
            }
            .accessibilityIdentifier("tools-level")
        }
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.secondary)
            .textCase(.uppercase)
            .padding(.horizontal, 8)
            .padding(.top, 10)
            .padding(.bottom, 2)
    }

    private func segmentRow(_ segment: Segment, selected: Bool) -> some View {
        Button {
            scopeName = segment.scope.key
        } label: {
            HStack(spacing: 7) {
                if let agent = segment.agent {
                    AgentAvatar(agent: agent, size: 17)
                } else {
                    Image(systemName: segment.icon)
                        .font(.caption)
                        .foregroundStyle(selected ? Color.accentColor : .secondary)
                        .frame(width: 17, alignment: .center)
                }
                Text(segment.title)
                    .font(.callout)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                if hasCustomConfig(segment.scope) {
                    Circle()
                        .fill(Color.accentColor.opacity(0.8))
                        .frame(width: 6, height: 6)
                        .help("Has custom tools, skills, or overrides")
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(selected ? Color.accentColor.opacity(0.16) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// A project's, Studio's, Agent's, or Chat's Tools… sheet.
struct ToolsSheet: View {
    let scope: ToolScope
    let folder: String?
    let name: String
    var parentScopes: [ToolScope]? = nil
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Tools").font(.title2.weight(.semibold))
                    Text(name).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(20)
            Divider()
            ToolsPanel(scope: scope, title: name, showHeaderTitle: false, projectFolder: folder, parentScopes: parentScopes)
        }
        .frame(width: 680, height: 680)
    }
}

extension ToolsSheet {
    static func project(_ folder: String, name: String) -> ToolsSheet {
        let reg = ContextTags.load()
        let tags = reg.slugs(forProject: folder).filter { reg.tag(for: $0) != nil }.sorted()
        return ToolsSheet(scope: .project(folder), folder: folder, name: name, parentScopes: [.chatterbox] + tags.map { .tag($0) })
    }
    static func studio(_ studio: Studio) -> ToolsSheet {
        let reg = ContextTags.load()
        let tags = (studio.tags ?? []).map(ContextTag.normalizeSlug).filter { reg.tag(for: $0) != nil }.sorted()
        return ToolsSheet(scope: .studio(studio.id), folder: studio.folder, name: studio.name, parentScopes: [.chatterbox] + tags.map { .tag($0) })
    }
    static func hub(_ hub: Hub) -> ToolsSheet {
        let parents: [ToolScope] = [.chatterbox] + (hub.tagSlug.map { [.tag($0)] } ?? [])
        return ToolsSheet(scope: .hub(hub.id), folder: hub.folder, name: hub.name, parentScopes: parents)
    }
    static func agent(_ agent: Companion.Agent, folder: String?) -> ToolsSheet {
        ToolsSheet(
            scope: .agent(agent.id),
            folder: folder,
            name: "\(agent.name) (\(agent.displayScopeLabel))",
            parentScopes: ToolScopes.agentParentScopes(for: agent)
        )
    }
    static func chat(_ session: ChatSession) -> ToolsSheet {
        let parents = ToolScopes.scopes(for: session).filter { $0 != .chat(session.id) }
        return ToolsSheet(scope: .chat(session.id), folder: session.record.boundFolder, name: session.title, parentScopes: parents)
    }
}

/// One level's tools and skills, with an effective confirmation summary and live toggles.
struct ToolsPanel: View {
    let scope: ToolScope
    var title: String? = nil
    var showHeaderTitle = true
    var projectFolder: String?
    var parentScopes: [ToolScope]? = nil
    var onSetsChanged: (([String: ToolSet]) -> Void)? = nil
    @Environment(AppModel.self) private var model
    @State private var sets: [String: ToolSet] = [:]
    @State private var outside: [DiscoveredTool] = []
    @State private var libraryPacks: [(name: String, path: String, skillCount: Int)] = []
    @State private var editing: ToolServer?
    @State private var showingSkillPicker = false
    @State private var editingSkillFile: EditableMarkdownFile?
    @State private var activeTab: ToolsTab = .skills
    @State private var problem: String?
    private var catalog: SkillCatalogModel { .shared }

    private enum ToolsTab: String, CaseIterable, Identifiable {
        case skills = "Skills"
        case mcp = "MCP Servers"
        case connectors = "Connectors"
        var id: String { rawValue }
    }

    private var resolvedParentScopes: [ToolScope] {
        parentScopes ?? (scope == .chatterbox ? [] : [.chatterbox])
    }
    private var fullScopeChain: [ToolScope] { resolvedParentScopes + [scope] }
    private var set: ToolSet { ToolScopes.set(scope, in: sets) ?? ToolSet() }
    private var inheritedEffective: EffectiveTools {
        resolvedParentScopes.isEmpty ? EffectiveTools() : ToolScopes.effective(resolvedParentScopes, sets: sets)
    }
    private var currentEffective: EffectiveTools {
        ToolScopes.effective(fullScopeChain, sets: sets)
    }
    private var inheritedServers: [(server: ToolServer, source: String)] {
        let ownNames = Set(set.servers.map(\.name))
        var seen: [String: (ToolServer, String)] = [:]
        var order: [String] = []
        for parent in resolvedParentScopes {
            guard let parentSet = ToolScopes.set(parent, in: sets) else { continue }
            let label = scopeLabel(parent)
            for server in parentSet.servers where server.enabled && !ownNames.contains(server.name) {
                if seen[server.name] == nil { order.append(server.name) }
                seen[server.name] = (server, label)
            }
        }
        return order.compactMap { seen[$0] }
    }
    private var inheritedSkills: [(id: String, source: String, agents: [Backend])] {
        let own = Set(set.skills)
        var seen: [String: (String, [Backend])] = [:]
        var order: [String] = []
        for parent in resolvedParentScopes {
            guard let parentSet = ToolScopes.set(parent, in: sets) else { continue }
            let label = scopeLabel(parent)
            for id in parentSet.skills where !own.contains(id) {
                if seen[id] == nil { order.append(id) }
                seen[id] = (label, parentSet.skillAgents[id] ?? Backend.allCases)
            }
        }
        return order.compactMap { id in
            guard let info = seen[id] else { return nil }
            return (id, info.0, info.1)
        }
    }
    private var inheritedSkillFolders: [(folder: String, source: String, agents: [Backend])] {
        let ownFolders = Set(set.skillFolders)
        var seen = Set<String>()
        var result: [(String, String, [Backend])] = []
        for parent in resolvedParentScopes {
            guard let parentSet = ToolScopes.set(parent, in: sets) else { continue }
            let label = scopeLabel(parent)
            for folder in parentSet.skillFolders where !ownFolders.contains(folder) && seen.insert(folder).inserted {
                result.append((folder, label, parentSet.skillFolderAgents[folder] ?? Backend.allCases))
            }
        }
        return result
    }
    private var activeServerCount: Int {
        var names = Set(currentEffective.servers.map(\.name))
        for item in outside where item.kind == .server && item.enabledThere && !currentEffective.isOff(item.offKey) {
            names.insert(item.name)
        }
        return names.count
    }
    private var activeSkillCount: Int {
        var names = Set(currentEffective.skills.filter {
            SkillCatalog.resolvePath(id: $0) != nil && !currentEffective.isOff(ToolKey.skill($0))
        })
        for (name, _) in ChatSession.skillPaths(currentEffective.skillFolders) where !currentEffective.isOff(ToolKey.skill(name)) {
            names.insert(name)
        }
        for item in outside where item.kind == .skill && item.enabledThere && !currentEffective.isOff(item.offKey) {
            names.insert(item.name)
        }
        return names.count
    }
    private var levelName: String {
        switch scope {
        case .chatterbox: "every session"
        case .tag(let slug): "sessions using the \(ContextTags.load().tag(for: slug)?.name ?? slug) Playbook"
        case .hub: "this Hub and its Spaces"
        case .studios, .studio: "this Studio's sessions"
        case .project: "this project's sessions"
        case .chats: "standalone chats"
        case .agent: "this Agent's sessions"
        case .chat: "this chat"
        }
    }
    private func scopeLabel(_ s: ToolScope) -> String {
        switch s {
        case .chatterbox: return "All Sessions"
        case .tag(let slug): return (ContextTags.load().tag(for: slug)?.name ?? slug) + " Playbook"
        case .hub(let id): return model.hub(id)?.name ?? "Hub"
        case .studios: return "Studios"
        case .studio(let id): return model.studio(id)?.name ?? "Studio"
        case .project(let folder): return URL(fileURLWithPath: folder).lastPathComponent
        case .chats: return "All Standalone Chats"
        case .agent(let id): return AgentModel.shared.agent(id: id)?.name ?? "Agent"
        case .chat(let id): return model.sessions.first(where: { $0.id == id })?.title ?? "Chat"
        }
    }
    private var inheritanceTrail: String {
        let parents = resolvedParentScopes.map { scopeLabel($0) }
        let leaf = title ?? scopeLabel(scope)
        return (parents + [leaf]).joined(separator: " \u{203A} ")
    }

    var body: some View {
        VStack(spacing: 0) {
            confirmationHeader
            Picker("", selection: $activeTab) {
                ForEach(ToolsTab.allCases) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 20)
            .padding(.bottom, 10)
            Divider()
            Form {
                switch activeTab {
                case .skills:
                    skillsSection
                case .mcp:
                    serversSection(kind: .command, title: "Local MCP servers",
                                   note: "Servers agents run on this Mac. On here applies to \(levelName).")
                    serversSection(kind: .url, title: "Remote MCP servers",
                                   note: "Remote MCP servers by URL. On here applies to \(levelName).")
                case .connectors:
                    connectorsOnlySection
                }
                if let problem { Text(problem).foregroundStyle(.orange).font(.callout) }
            }
            .formStyle(.grouped)
        }
        .task { reload() }
        .sheet(item: $editing) { server in
            ToolServerEditor(server: server, isNew: !set.servers.contains { $0.id == server.id }) { saved in
                change { s in
                    if let i = s.servers.firstIndex(where: { $0.id == saved.id }) { s.servers[i] = saved } else { s.servers.append(saved) }
                }
            } onDelete: {
                change { $0.servers.removeAll { $0.id == server.id } }
            }
        }
        .sheet(isPresented: $showingSkillPicker) {
            let inheritedMap = Dictionary(uniqueKeysWithValues: inheritedSkills.map { ($0.id, $0.source) })
            SkillPickerSheet(
                scopeTitle: title ?? scopeLabel(scope),
                inherited: inheritedMap,
                selected: Set(set.skills)
            ) { chosen in
                change { s in
                    let sorted = chosen.sorted()
                    s.skills = sorted
                    s.skillAgents = s.skillAgents.filter { chosen.contains($0.key) }
                    for id in sorted {
                        s.off.removeAll { $0 == ToolKey.skill(id) }
                    }
                }
            }
        }
        .sheet(item: $editingSkillFile) { file in
            MarkdownFileEditorSheet(file: file)
                .onDisappear { catalog.reload() }
        }
    }

    private var confirmationHeader: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                if showHeaderTitle, let title {
                    Text(title).font(.headline)
                }
                Text(resolvedParentScopes.isEmpty ? "Universal baseline inherited by every segment" : inheritanceTrail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 8)
            HStack(spacing: 6) {
                summaryPill("\(activeServerCount) MCP \(activeServerCount == 1 ? "server" : "servers")", icon: "wrench.and.screwdriver")
                summaryPill("\(activeSkillCount) \(activeSkillCount == 1 ? "skill" : "skills")", icon: "sparkles")
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
    }

    private func summaryPill(_ text: String, icon: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon).font(.caption2)
            Text(text).font(.caption.weight(.medium))
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Capsule().fill(Color.primary.opacity(0.07)))
    }

    // MARK: Sections

    @ViewBuilder
    private func serversSection(kind: ToolServer.Kind, title: String, note: String) -> some View {
        Section {
            ForEach(set.servers.filter { $0.kind == kind }) { server in
                ownRow(server)
            }
            ForEach(inheritedServers.filter { $0.server.kind == kind }, id: \.server.id) { item in
                toggleRow(item.server.name, detail: detail(item.server), source: item.source, agents: item.server.agents, key: ToolKey.server(item.server.name))
            }
            ForEach(outside.filter { $0.kind == .server && ((kind == .url) == $0.detail.hasPrefix("http")) }) { item in
                outsideRow(item)
            }
        } header: {
            HStack {
                Text(title)
                Spacer()
                Button(kind == .url ? "Add Remote Server" : "Add Server", systemImage: "plus") {
                    editing = ToolServer(name: "", kind: kind)
                }
                .buttonStyle(.borderless)
            }
        } footer: {
            Text(note).font(.caption).foregroundStyle(.secondary)
        }
    }

    private var connectorsOnlySection: some View {
        let accounts = outside.filter { $0.kind == .connector }
        return Section {
            if accounts.isEmpty {
                Text("No account connectors discovered yet. Connect accounts on claude.ai or chatgpt.com and start a Claude or Codex chat.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(accounts) { item in
                    toggleRow(item.name, detail: item.detail, source: item.source == .codex ? "ChatGPT" : "claude.ai", agents: item.agents, key: item.offKey)
                }
            }
        } header: {
            Text("Account connectors")
        } footer: {
            Text("Connected on claude.ai or chatgpt.com; allow or block each connector for \(levelName).")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var skillsSection: some View {
        let managedIDs = Set(set.skills + inheritedSkills.map(\.id))
        let externalSkills = outside.filter { $0.kind == .skill && !managedIDs.contains(SkillCatalog.normalizeSlug($0.name)) }
        let hasAnything = !set.skills.isEmpty || !inheritedSkills.isEmpty || !set.skillFolders.isEmpty || !inheritedSkillFolders.isEmpty || !externalSkills.isEmpty
        return Section {
            if !hasAnything {
                HStack {
                    Text("No skills selected for \(levelName).")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Select Skills\u{2026}") { showingSkillPicker = true }
                }
            }
            ForEach(set.skills, id: \.self) { id in
                catalogSkillRow(
                    id: id,
                    source: "Added here",
                    agents: set.skillAgents[id] ?? Backend.allCases,
                    removable: true
                )
            }
            ForEach(inheritedSkills, id: \.id) { item in
                catalogSkillRow(
                    id: item.id,
                    source: item.source,
                    agents: item.agents,
                    removable: false
                )
            }
            ForEach(set.skillFolders, id: \.self) { folder in
                skillPackRows(
                    folder: folder,
                    source: "Custom folder",
                    agents: set.skillFolderAgents[folder] ?? Backend.allCases,
                    removable: true
                )
            }
            ForEach(inheritedSkillFolders, id: \.folder) { item in
                skillPackRows(
                    folder: item.folder,
                    source: item.source,
                    agents: item.agents,
                    removable: false
                )
            }
            ForEach(externalSkills) { item in
                skillRow(item)
            }
        } header: {
            HStack(spacing: 8) {
                Text("Skills")
                Spacer()
                Button("Select Skills\u{2026}", systemImage: "plus") {
                    catalog.reload()
                    showingSkillPicker = true
                }
                .buttonStyle(.borderless)
                Menu {
                    Button("Open Skills Directory\u{2026}") {
                        AppPreferences.defaults.set("skills", forKey: "settingsPage")
                        model.showingSettings = true
                    }
                    Divider()
                    Button("Add Custom Skill Folder\u{2026}") { addSkillFolder() }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .foregroundStyle(.secondary)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }
        } footer: {
            Text("Skills from your Skills Directory (\(SkillCatalog.directory.lastPathComponent)/) load identically across Claude, Codex, and Gemini. Toggle any skill on or off for \(levelName).")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func catalogSkillRow(id: String, source: String, agents: [Backend], removable: Bool) -> some View {
        let entry = catalog.entry(id: id)
        let missing = entry == nil
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(entry?.name ?? id)
                        .foregroundStyle(currentEffective.isOff(ToolKey.skill(id)) ? .secondary : .primary)
                    if let cats = entry?.categories, !cats.isEmpty {
                        ForEach(cats.prefix(2), id: \.self) { cat in
                            Text(cat)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(Color.primary.opacity(0.07)))
                        }
                    }
                    if missing {
                        Text("Missing from Skills/")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                }
                if let desc = entry?.description, !desc.isEmpty {
                    Text(desc)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                } else {
                    Text(id)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            agentBadges(agents)
            badge(source)
            if let entry {
                Button {
                    editingSkillFile = EditableMarkdownFile(
                        title: "\(entry.name) \u{00B7} SKILL.md",
                        subtitle: "Skill (\(entry.id))",
                        path: entry.skillFilePath
                    )
                } label: {
                    Image(systemName: "doc.text")
                }
                .buttonStyle(.borderless)
                .help("Edit SKILL.md")
            }
            if removable {
                Button {
                    change {
                        $0.skills.removeAll { $0 == id }
                        $0.skillAgents[id] = nil
                    }
                } label: {
                    Image(systemName: "minus.circle")
                }
                .buttonStyle(.borderless)
                .help("Remove skill from this level")
            }
            offSwitch(ToolKey.skill(id), offThere: false)
        }
    }

    @ViewBuilder
    private func skillPackRows(folder: String, source: String, agents: [Backend], removable: Bool) -> some View {
        let skills = ChatSession.skillPaths([folder])
        let packName = URL(fileURLWithPath: folder).lastPathComponent
        if skills.count == 1, let only = skills.first {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(only.0)
                    Text(folder).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                Spacer()
                agentBadges(agents)
                badge(source)
                if removable {
                    Button { change { $0.skillFolders.removeAll { $0 == folder }; $0.skillFolderAgents[folder] = nil } } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless).help("Remove this skill folder")
                }
                offSwitch(ToolKey.skill(only.0), offThere: false)
            }
        } else {
            let activeInPack = skills.filter { !currentEffective.isOff(ToolKey.skill($0.0)) }.count
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Image(systemName: "folder.fill").font(.caption).foregroundStyle(.secondary)
                    Text(packName).font(.subheadline.weight(.medium))
                    Text("\(activeInPack) of \(skills.count) on")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    agentBadges(agents)
                    badge(source)
                    if removable {
                        Button { change { $0.skillFolders.removeAll { $0 == folder }; $0.skillFolderAgents[folder] = nil } } label: { Image(systemName: "minus.circle") }
                            .buttonStyle(.borderless).help("Remove this skill pack")
                    }
                }
                if skills.isEmpty {
                    Text(folder).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                } else {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(skills, id: \.0) { skill in
                            HStack(spacing: 8) {
                                Text(skill.0)
                                    .font(.callout)
                                    .foregroundStyle(currentEffective.isOff(ToolKey.skill(skill.0)) ? .secondary : .primary)
                                Spacer()
                                offSwitch(ToolKey.skill(skill.0), offThere: false)
                            }
                            .padding(.leading, 18)
                        }
                    }
                }
            }
            .padding(.vertical, 2)
        }
    }

    // MARK: Rows

    private func ownRow(_ server: ToolServer) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(server.name)
                Text(detail(server)).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            Spacer()
            agentBadges(server.agents)
            badge("Added here")
            Button("Edit") { editing = server }.buttonStyle(.borderless)
            Toggle("", isOn: Binding(get: { server.enabled }, set: { on in
                change { s in if let i = s.servers.firstIndex(where: { $0.id == server.id }) { s.servers[i].enabled = on } }
            })).labelsHidden().toggleStyle(.switch)
        }
    }

    private func outsideRow(_ item: DiscoveredTool) -> some View {
        let imported = (sets[scope.key]?.servers ?? []).contains { $0.name == ToolServer.cleanName(item.name) }
        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(item.name)
                Text(item.detail).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            Spacer()
            agentBadges(item.agents)
            badge("From \(item.source.rawValue)")
            if let server = item.importable, !imported {
                Button("Import") { importServer(server) }.buttonStyle(.borderless)
                    .help("Copy it into Chatterbox at this level. Your own config file isn't changed.")
            }
            offSwitch(item.offKey, offThere: !item.enabledThere)
        }
    }

    /// A skill the agents have: which agents, Share with missing providers, and a note when copies differ.
    private func skillRow(_ item: DiscoveredTool) -> some View {
        let shared = sets[scope.key]?.skillFolders.contains(item.detail) == true
        let missing = Backend.allCases.filter { !item.agents.contains($0) }
        let shareLabel: String? = missing.isEmpty ? nil : (missing.count == 1 ? "Share with \(missing[0].label)" : "Share with all")
        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(item.name)
                    if item.drift {
                        Text("Different versions").font(.caption2).foregroundStyle(.orange)
                            .help("Claude and Codex each have their own copy of this skill, and they differ. Keep one in a shared folder (for example ~/.agents/skills) to use the same version in both.")
                    }
                }
                Text(item.detail).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            Spacer()
            agentBadges(shared ? Backend.allCases : item.agents)
            badge("From \(item.source.rawValue)")
            if FileManager.default.fileExists(atPath: item.detail + "/SKILL.md"),
               SkillCatalog.resolvePath(id: SkillCatalog.normalizeSlug(item.name)) == nil {
                Button("Import to Skills") {
                    importExternalSkill(item)
                }
                .buttonStyle(.borderless)
                .help("Copy into \(SkillCatalog.directory.lastPathComponent)/ and attach here")
            }
            if let shareLabel, !item.drift {
                if shared {
                    Button("Stop Sharing") {
                        change { $0.skillFolders.removeAll { $0 == item.detail }; $0.skillFolderAgents[item.detail] = nil }
                    }.buttonStyle(.borderless)
                } else {
                    Button(shareLabel) {
                        change {
                            if !$0.skillFolders.contains(item.detail) { $0.skillFolders.append(item.detail) }
                            $0.skillFolderAgents[item.detail] = missing
                        }
                    }
                    .buttonStyle(.borderless)
                    .help("Other providers get this skill too, from the same folder")
                }
            }
            offSwitch(item.offKey, offThere: !item.enabledThere)
        }
    }

    private func toggleRow(_ name: String, detail: String, source: String, agents: [Backend], key: String, offThere: Bool = false) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(name)
                Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            Spacer()
            agentBadges(agents)
            badge(source)
            offSwitch(key, offThere: offThere)
        }
    }

    /// On unless this level (or a broader level) turned it off; narrower levels can switch an
    /// inherited off item back on for themselves via `ToolSet.on`.
    @ViewBuilder
    private func offSwitch(_ key: String, offThere: Bool) -> some View {
        let offAbove = inheritedEffective.off.contains(key)
        let isOn: Bool = set.off.contains(key) ? false : (set.on.contains(key) ? true : !offAbove)
        if offThere {
            Text("Off in its own config").font(.caption).foregroundStyle(.secondary)
        } else {
            HStack(spacing: 6) {
                if offAbove {
                    Text(isOn ? "On here" : "Off above")
                        .font(.caption2)
                        .foregroundStyle(isOn ? Color.accentColor : .secondary)
                }
                Toggle("", isOn: Binding(get: { isOn }, set: { on in
                    change { s in
                        if offAbove {
                            s.off.removeAll { $0 == key }
                            if on {
                                if !s.on.contains(key) { s.on.append(key) }
                            } else {
                                s.on.removeAll { $0 == key }
                            }
                        } else {
                            s.on.removeAll { $0 == key }
                            if on {
                                s.off.removeAll { $0 == key }
                            } else if !s.off.contains(key) {
                                s.off.append(key)
                            }
                        }
                    }
                })).labelsHidden().toggleStyle(.switch)
            }
        }
    }

    private func agentBadges(_ agents: [Backend]) -> some View {
        HStack(spacing: 3) {
            ForEach(agents) { agent in
                Image(agent.iconName).resizable().scaledToFit().frame(width: 12, height: 12).foregroundStyle(.secondary)
                    .help(agent.label)
            }
        }
    }

    private func badge(_ text: String) -> some View {
        Text(text).font(.caption2).foregroundStyle(.secondary)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(Capsule().fill(Color.primary.opacity(0.08)))
    }

    private func detail(_ server: ToolServer) -> String {
        server.kind == .url ? server.url : ([server.command] + server.args).joined(separator: " ")
    }

    // MARK: Changes

    private func reload() {
        // Each Studio has its own set now: the old shared one is copied into each, once.
        if case .studio = scope {
            do { try ToolScopes.migrateStudios(model.studios.map(\.id)) } catch { problem = "Couldn't save: \(error.localizedDescription)" }
        }
        sets = ToolScopes.load()
        onSetsChanged?(sets)
        catalog.reload()
        libraryPacks = ToolScopes.skillLibraryPacks()
        let folder = projectFolder
        Task.detached(priority: .userInitiated) {
            let found = ToolDiscovery.discover(projectFolder: folder)
            await MainActor.run { outside = found }
        }
    }

    private func change(_ edit: (inout ToolSet) -> Void) {
        var next = ToolScopes.set(scope, in: sets) ?? ToolSet()
        edit(&next)
        sets[scope.key] = next
        do {
            try ToolScopes.save(sets)
            onSetsChanged?(sets)
            problem = nil
            // Nothing to send: each chat picks the change up with its next message (Claude
            // restarts its process then; Codex reloads its thread from the configuration key).
        } catch {
            problem = "Couldn't save: \(error.localizedDescription)"
        }
    }

    private func importServer(_ server: ToolServer) {
        var copy = server
        copy.id = UUID()
        change { $0.servers.append(copy) }
        editing = copy
    }

    private func importExternalSkill(_ item: DiscoveredTool) {
        let url = URL(fileURLWithPath: item.detail, isDirectory: true)
        do {
            let imported = try SkillCatalog.importFolder(from: url)
            catalog.reload()
            if let first = imported.first {
                change { s in
                    if !s.skills.contains(first.id) { s.skills.append(first.id) }
                }
            }
        } catch {
            problem = "Couldn't import skill: \(error.localizedDescription)"
        }
    }

    private func addSkillFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Add"
        panel.message = "A skill folder (with SKILL.md), or a folder of skills"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        change { if !$0.skillFolders.contains(url.path) { $0.skillFolders.append(url.path) } }
    }
}

/// Adding or editing a server: a command or a URL, keys from Secrets, which agents get it.
struct ToolServerEditor: View {
    @State var server: ToolServer
    let isNew: Bool
    let save: (ToolServer) -> Void
    let onDelete: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var argsText = ""
    @State private var keyName = ""
    @State private var keySecret = ""

    private var secrets: [SecretEntry] { SecretVault.shared.entries }
    private var valid: Bool {
        !ToolServer.cleanName(server.name).isEmpty && (server.kind == .url ? URL(string: server.url)?.scheme?.hasPrefix("http") == true : !server.command.isEmpty)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Form {
                TextField("Name", text: $server.name, prompt: Text("linear"))
                Picker("Kind", selection: $server.kind) {
                    Text("Command").tag(ToolServer.Kind.command)
                    Text("URL").tag(ToolServer.Kind.url)
                }.pickerStyle(.segmented)
                if server.kind == .command {
                    TextField("Command", text: $server.command, prompt: Text("/usr/local/bin/my-mcp"))
                    TextField("Arguments", text: $argsText, prompt: Text("--stdio"))
                    Section("Keys from Secrets") {
                        ForEach(server.secretEnv.sorted(by: { $0.key < $1.key }), id: \.key) { name, variable in
                            HStack {
                                Text(name).font(.body.monospaced())
                                Text("\u{2190} \(variable)").foregroundStyle(.secondary)
                                Spacer()
                                Button { server.secretEnv[name] = nil } label: { Image(systemName: "minus.circle") }.buttonStyle(.borderless)
                            }
                        }
                        HStack {
                            TextField("Variable", text: $keyName, prompt: Text("API_KEY")).frame(width: 140)
                            Picker("from", selection: $keySecret) {
                                Text("Choose a secret").tag("")
                                ForEach(secrets) { Text($0.name).tag($0.variable) }
                            }
                            Button("Add") { server.secretEnv[keyName] = keySecret; keyName = ""; keySecret = "" }
                                .disabled(keyName.isEmpty || keySecret.isEmpty)
                        }
                        if secrets.isEmpty { Text("Add keys in Settings \u{2192} Secrets first.").font(.caption).foregroundStyle(.secondary) }
                    }
                } else {
                    TextField("URL", text: $server.url, prompt: Text("https://mcp.example.com/mcp"))
                    Picker("Token", selection: Binding(get: { server.bearerSecret ?? "" }, set: { server.bearerSecret = $0.isEmpty ? nil : $0 })) {
                        Text("None").tag("")
                        ForEach(secrets) { Text($0.name).tag($0.variable) }
                    }
                    .help("Sent as a bearer token. Servers that need a browser sign-in: sign in from the agent's own settings.")
                }
                Section("Models") {
                    ForEach(Backend.allCases) { agent in
                        Toggle(agent.label, isOn: Binding(get: { server.agents.contains(agent) }, set: { on in
                            if on { server.agents.append(agent) } else { server.agents.removeAll { $0 == agent } }
                        }))
                    }
                }
            }
            .formStyle(.grouped)
            HStack {
                if !isNew { Button("Delete Server", role: .destructive) { onDelete(); dismiss() } }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(isNew ? "Add" : "Save") {
                    server.name = ToolServer.cleanName(server.name)
                    server.args = argsText.split(separator: " ").map(String.init)
                    save(server)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!valid || server.agents.isEmpty)
            }
            .padding(16)
        }
        .frame(width: 520, height: 560)
        .onAppear { argsText = server.args.joined(separator: " ") }
    }
}

/// In a chat's Session tools: the MCP servers this chat's agent loads (its own config's, and
/// what Chatterbox adds or switched off), whether their tools load on demand, and where to
/// change it.
struct SessionToolsSummary: View {
    let session: ChatSession
    @Environment(AppModel.self) private var model
    @State private var editingProject = false
    @State private var editingStudio: Studio?
    @State private var editingAgent: Companion.Agent?
    @State private var editingChat = false
    @State private var servers: [ToolDiscovery.LoadedServer]?
    @State private var scopedSkills: [String] = []

    private var deskAgent: Companion.Agent? {
        guard let aid = session.record.agentID else { return nil }
        return AgentModel.shared.agent(id: aid)
    }

    var body: some View {
        let backend = session.record.backend
        let tools = ToolScopes.effective(for: session)
        let loadKey = "\(session.id.uuidString)|\(backend.rawValue)|\(session.record.boundFolder ?? "")|\(tools.skills.count)|\(tools.off.count)|\(tools.servers.count)"
        // Servers are listed above; this is skills, connectors and ChatGPT apps.
        let otherOff = tools.off.filter { !$0.hasPrefix("server:") }.sorted()
        VStack(alignment: .leading, spacing: 6) {
            Text("Tools").font(.subheadline.weight(.semibold))
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    if let servers {
                        if servers.isEmpty {
                            Text("No MCP servers in \(backend.label)'s config or Chatterbox.").font(.caption).foregroundStyle(.secondary)
                        } else {
                            Text("MCP servers \(backend.label) loads").font(.caption.weight(.medium))
                            VStack(alignment: .leading, spacing: 3) {
                                ForEach(servers) { serverRow($0) }
                            }
                        }
                    } else {
                        ProgressView().controlSize(.small)
                    }
                    if !scopedSkills.isEmpty {
                        Text("Scoped skills: " + scopedSkills.joined(separator: ", "))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if backend == .claude {
                        Text(session.claudeToolSearch ? "Tool search is on: MCP tools load on demand." : "Tool search is off: every MCP tool loads at the start.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if !otherOff.isEmpty {
                        Text("Off: " + otherOff.map { $0.split(separator: ":", maxSplits: 1).last.map(String.init) ?? $0 }.joined(separator: ", "))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                if let agent = deskAgent {
                    Button("Edit for \(agent.name)\u{2026}") { editingAgent = agent }
                        .sheet(item: $editingAgent) {
                            ToolsSheet.agent($0, folder: session.record.boundFolder).environment(model)
                        }
                }
                if let folder = ToolScopes.projectFolder(of: session) {
                    Button("Edit for \(session.projectName)\u{2026}") { editingProject = true }
                        .sheet(isPresented: $editingProject) {
                            ToolsSheet.project(folder, name: session.projectName).environment(model)
                        }
                }
                if let studio = model.studio(session.record.studioID) {
                    Button("Edit for \(studio.name)\u{2026}") { editingStudio = studio }
                        .sheet(item: $editingStudio) { ToolsSheet.studio($0).environment(model) }
                }
                if deskAgent == nil && ToolScopes.projectFolder(of: session) == nil && session.record.studioID == nil {
                    Button("Edit for This Chat\u{2026}") { editingChat = true }
                        .sheet(isPresented: $editingChat) { ToolsSheet.chat(session).environment(model) }
                }
                Button("Open in Settings\u{2026}") {
                    AppPreferences.defaults.set("tools", forKey: "settingsPage")
                    let targetScope: ToolScope = deskAgent.map { .agent($0.id) }
                        ?? model.studio(session.record.studioID).map { .studio($0.id) }
                        ?? ToolScopes.projectFolder(of: session).map { .project($0) }
                        ?? .chat(session.id)
                    AppPreferences.defaults.set(targetScope.key, forKey: "toolsSettingsScope")
                    model.showingSettings = true
                }
            }
            .buttonStyle(.link).font(.caption)
        }
        .accessibilityElement(children: .contain)
        .task(id: loadKey) {
            let backend = session.record.backend, folder = session.record.boundFolder, tools = ToolScopes.effective(for: session)
            let result = await Task.detached(priority: .userInitiated) {
                (
                    ToolDiscovery.loadedServers(backend, projectFolder: folder, tools: tools),
                    ChatSession.activeSkillPaths(tools, for: backend).map(\.0)
                )
            }.value
            guard !Task.isCancelled else { return }
            servers = result.0
            scopedSkills = result.1
        }
    }

    private func serverRow(_ server: ToolDiscovery.LoadedServer) -> some View {
        let note: String = switch server.state {
        case .on: "From \(server.source)"
        case .offInChatterbox: "Off in Chatterbox"
        case .offInConfig: "Off in its config"
        case .addedInChatterbox: "Added in Chatterbox"
        }
        let off = server.state == .offInChatterbox || server.state == .offInConfig
        return HStack(spacing: 6) {
            Text(server.name).font(.caption).strikethrough(off).foregroundStyle(off ? .secondary : .primary)
                .lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 8)
            Text(note).font(.caption2).foregroundStyle(server.state == .addedInChatterbox ? Color.accentColor : .secondary)
        }
    }
}
