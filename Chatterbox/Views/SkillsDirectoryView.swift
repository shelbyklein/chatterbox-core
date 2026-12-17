import AppKit
import SwiftUI

/// Settings → Skills: canonical directory of all managed skills (`~/Chatterbox/Skills/`).
/// Browse by category, toggle Global availability, assign to Playbooks/Hubs/Spaces/Agents,
/// create new skills, import existing folders or external CLI skills, and edit `SKILL.md` in place.
struct SkillsDirectoryView: View {
    @Environment(AppModel.self) private var model
    private var desk: DeskModel { .shared }
    private var catalog: SkillCatalogModel { .shared }

    @State private var searchText = ""
    @State private var selectedFilter: Filter = .all
    @State private var savedSets: [String: ToolSet] = [:]
    @State private var tagRegistry = ContextTags.load()
    @State private var externalSkills: [DiscoveredTool] = []

    @State private var showingNewSkill = false
    @State private var showingAddCategory = false
    @State private var newCategoryName = ""
    @State private var selectedSkillID: String?
    @State private var editingMarkdownFile: EditableMarkdownFile?
    @State private var editingMetadata: SkillEntry?
    @State private var deletingSkill: SkillEntry?
    @State private var statusBanner: String?
    @State private var errorMessage: String?

    private enum Filter: Hashable {
        case all
        case global
        case uncategorized
        case category(String)
    }

    private var globalSkillIDs: Set<String> {
        let set = savedSets[ToolScope.chatterbox.key] ?? ToolSet()
        let off = Set(set.off)
        return Set(set.skills.filter { !off.contains(ToolKey.skill($0)) })
    }

    private var uncategorizedCount: Int {
        catalog.entries.filter(\.categories.isEmpty).count
    }

    private var filteredEntries: [SkillEntry] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        return catalog.entries.filter { entry in
            switch selectedFilter {
            case .all:
                break
            case .global:
                guard globalSkillIDs.contains(entry.id) else { return false }
            case .uncategorized:
                guard entry.categories.isEmpty else { return false }
            case .category(let cat):
                guard entry.categories.contains(where: { $0.caseInsensitiveCompare(cat) == .orderedSame }) else { return false }
            }
            guard !q.isEmpty else { return true }
            if entry.name.localizedCaseInsensitiveContains(q) { return true }
            if entry.id.localizedCaseInsensitiveContains(q) { return true }
            if entry.description.localizedCaseInsensitiveContains(q) { return true }
            if entry.categories.contains(where: { $0.localizedCaseInsensitiveContains(q) }) { return true }
            return false
        }
    }

    private var importableExternalSkills: [DiscoveredTool] {
        let existing = Set(catalog.entries.map(\.id))
        var seen = Set<String>()
        return externalSkills.filter { item in
            let slug = SkillCatalog.normalizeSlug(item.name)
            guard !slug.isEmpty, !existing.contains(slug), seen.insert(slug).inserted else { return false }
            return FileManager.default.fileExists(atPath: item.detail + "/SKILL.md")
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            categoryBar
            Divider()
            if let errorMessage {
                bannerRow(errorMessage, tint: .orange) { self.errorMessage = nil }
            } else if let statusBanner {
                bannerRow(statusBanner, tint: .accentColor) { self.statusBanner = nil }
            }
            contentArea
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task { reloadAll() }
        .sheet(isPresented: $showingNewSkill) {
            SkillCreateSheet(categories: availableCategories) { entry, enableGlobally in
                if enableGlobally { setGlobal(entry.id, enabled: true) }
                catalog.reload()
                statusBanner = "Created \u{201C}\(entry.name)\u{201D} in \(SkillCatalog.directory.lastPathComponent)/\(entry.id)."
            }
        }
        .sheet(item: $editingMetadata) { entry in
            SkillMetadataEditorSheet(entry: entry, allCategories: availableCategories) {
                catalog.reload()
                statusBanner = "Updated \u{201C}\(entry.name)\u{201D}."
            }
        }
        .sheet(item: $editingMarkdownFile) { file in
            MarkdownFileEditorSheet(file: file)
                .onDisappear { catalog.reload() }
        }
        .alert("Delete \u{201C}\(deletingSkill?.name ?? "")\u{201D}?", isPresented: Binding(
            get: { deletingSkill != nil },
            set: { if !$0 { deletingSkill = nil } }
        )) {
            Button("Move to Trash", role: .destructive) {
                if let entry = deletingSkill { deleteSkill(entry) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Moves \(deletingSkill?.folderPath ?? "") to the Trash and removes it from your Skills Directory and Chatterbox scopes.")
        }
    }

    private var availableCategories: [String] {
        var cats = catalog.categories
        for fallback in SkillCatalog.defaultCategories where !cats.contains(where: { $0.caseInsensitiveCompare(fallback) == .orderedSame }) {
            cats.append(fallback)
        }
        return cats
    }

    // MARK: Top Controls

    private var headerBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("Search \(catalog.entries.count) skills\u{2026}", text: $searchText)
                    .textFieldStyle(.plain)
                    .font(.callout)
                if !searchText.isEmpty {
                    Button { searchText = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.06)))
            .frame(maxWidth: 320)

            Spacer()

            Menu {
                Button("Import Skill or Pack Folder\u{2026}") { importFromPanel() }
                if !importableExternalSkills.isEmpty {
                    Divider()
                    Button("Import All External Skills (\(importableExternalSkills.count))") {
                        importExternalSkills(importableExternalSkills)
                    }
                    Menu("Import One External Skill") {
                        ForEach(importableExternalSkills) { item in
                            Button("\(item.name) (\(item.source.rawValue))") {
                                importExternalSkills([item])
                            }
                        }
                    }
                }
            } label: {
                Label("Import", systemImage: "square.and.arrow.down")
            }
            .menuStyle(.borderedButton)
            .fixedSize()

            Button {
                let dir = SkillCatalog.ensureDirectory()
                NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: dir.path)
            } label: {
                Image(systemName: "folder")
            }
            .help("Reveal \(SkillCatalog.directory.path) in Finder")

            Button {
                showingNewSkill = true
            } label: {
                Label("New Skill", systemImage: "plus")
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(.horizontal, 28)
        .padding(.top, 10)
        .padding(.bottom, 8)
    }

    private var categoryBar: some View {
        let entries = catalog.entries
        var countsByCategory: [String: Int] = [:]
        var uncategorized = 0
        for entry in entries {
            if entry.categories.isEmpty {
                uncategorized += 1
            } else {
                var seen = Set<String>()
                for cat in entry.categories {
                    let key = cat.lowercased()
                    if seen.insert(key).inserted {
                        countsByCategory[key, default: 0] += 1
                    }
                }
            }
        }
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                filterChip("All", count: entries.count, active: selectedFilter == .all) {
                    selectedFilter = .all
                }
                filterChip("Global", count: globalSkillIDs.count, icon: "globe", active: selectedFilter == .global) {
                    selectedFilter = .global
                }
                ForEach(catalog.categories, id: \.self) { cat in
                    let count = countsByCategory[cat.lowercased()] ?? 0
                    filterChip(cat, count: count, active: selectedFilter == .category(cat)) {
                        selectedFilter = .category(cat)
                    }
                }
                if uncategorized > 0 {
                    filterChip("Uncategorized", count: uncategorized, active: selectedFilter == .uncategorized) {
                        selectedFilter = .uncategorized
                    }
                }
                Button {
                    newCategoryName = ""
                    showingAddCategory = true
                } label: {
                    Label("Category", systemImage: "plus")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(Capsule().strokeBorder(Color.primary.opacity(0.16), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .popover(isPresented: $showingAddCategory, arrowEdge: .bottom) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("New Category").font(.headline)
                        TextField("e.g. Marketing, WordPress", text: $newCategoryName)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 210)
                            .onSubmit { commitNewCategory() }
                        HStack {
                            Spacer()
                            Button("Cancel") { showingAddCategory = false }
                            Button("Add") { commitNewCategory() }
                                .buttonStyle(.borderedProminent)
                                .disabled(SkillCatalog.cleanCategory(newCategoryName).isEmpty)
                        }
                    }
                    .padding(14)
                }
            }
            .padding(.horizontal, 28)
            .padding(.bottom, 10)
        }
    }

    private func filterChip(
        _ label: String,
        count: Int,
        icon: String? = nil,
        active: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if let icon {
                    Image(systemName: icon).font(.caption2)
                }
                Text(label).font(.caption.weight(active ? .semibold : .medium))
                Text("\(count)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(active ? Color.white.opacity(0.85) : .secondary)
            }
            .foregroundStyle(active ? Color.white : .primary)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(
                Capsule().fill(active ? Color.accentColor : Color.primary.opacity(0.07))
            )
        }
        .buttonStyle(.plain)
    }

    private func bannerRow(_ text: String, tint: Color, onDismiss: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            Text(text).font(.caption).foregroundStyle(tint)
            Spacer()
            Button { onDismiss() } label: {
                Image(systemName: "xmark").font(.caption2).foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 7)
        .background(tint.opacity(0.1))
    }

    private var currentEntry: SkillEntry? {
        if let selectedSkillID, let hit = filteredEntries.first(where: { $0.id == selectedSkillID }) { return hit }
        if let selectedSkillID, let hit = catalog.entries.first(where: { $0.id == selectedSkillID }) { return hit }
        return filteredEntries.first
    }

    // MARK: Skill List (Flat Repository + Scope Enablement)

    @ViewBuilder
    private var contentArea: some View {
        if catalog.entries.isEmpty {
            VStack(spacing: 12) {
                Image(systemName: "wand.and.stars")
                    .font(.system(size: 32))
                    .foregroundStyle(.secondary)
                Text("No skills in your Skills Directory yet")
                    .font(.headline)
                Text("Skills stored in \(SkillCatalog.directory.path) are shared cleanly across Claude, Codex, and Gemini and can be turned on globally or scoped to Playbooks, Hubs, Spaces, Agents, and Threads.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 460)
                HStack(spacing: 10) {
                    Button("Import Folder\u{2026}") { importFromPanel() }
                    Button("Create Skill\u{2026}") { showingNewSkill = true }
                        .buttonStyle(.borderedProminent)
                }
                .padding(.top, 4)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(32)
        } else {
            HStack(spacing: 0) {
                skillRepoSidebar
                    .frame(width: 280)
                Divider()
                if let entry = currentEntry {
                    skillInspector(entry)
                } else {
                    VStack(spacing: 8) {
                        Text("No matching skills").font(.headline)
                        Text("Try clearing your search or choosing another category.")
                            .font(.callout).foregroundStyle(.secondary)
                        Button("Show All Skills") {
                            searchText = ""
                            selectedFilter = .all
                        }
                        .padding(.top, 4)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var skillRepoSidebar: some View {
        let entries = filteredEntries
        let activeID = currentEntry?.id
        let globals = globalSkillIDs
        return ScrollView {
            LazyVStack(spacing: 3) {
                ForEach(entries) { entry in
                    let isSelected = activeID == entry.id
                    let isGlobal = globals.contains(entry.id)
                    let scopedCount = explicitSkillScopeCount(entry.id)
                    Button { selectedSkillID = entry.id } label: {
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(entry.name)
                                    .font(.callout.weight(isSelected ? .semibold : .medium))
                                    .lineLimit(1)
                                HStack(spacing: 4) {
                                    if let cat = entry.categories.first {
                                        Text(cat)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    } else {
                                        Text(entry.id)
                                            .font(.caption2.monospaced())
                                            .foregroundStyle(.secondary)
                                    }
                                    if entry.categories.count > 1 {
                                        Text("+\(entry.categories.count - 1)")
                                            .font(.caption2)
                                            .foregroundStyle(.tertiary)
                                    }
                                }
                            }
                            Spacer(minLength: 4)
                            if isGlobal {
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

    private func skillInspector(_ entry: SkillEntry) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        Text(entry.name).font(.title3.weight(.semibold))
                        Text(entry.id)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(Color.primary.opacity(0.06)))
                        ForEach(entry.categories, id: \.self) { cat in
                            Button { selectedFilter = .category(cat) } label: {
                                Text(cat)
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(Color.accentColor)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(Capsule().fill(Color.accentColor.opacity(0.14)))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    if !entry.description.isEmpty {
                        Text(entry.description)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(3)
                    }
                }
                Spacer(minLength: 8)
                HStack(spacing: 6) {
                    Button("SKILL.md") {
                        editingMarkdownFile = EditableMarkdownFile(
                            title: "\(entry.name) \u{00B7} SKILL.md",
                            subtitle: "Skill (\(entry.id))",
                            path: entry.skillFilePath
                        )
                    }
                    .help("Edit \(entry.skillFilePath)")

                    Menu {
                        Button("Edit Categories & Details\u{2026}") { editingMetadata = entry }
                        Button("Reveal in Finder") {
                            NSWorkspace.shared.selectFile(entry.skillFilePath, inFileViewerRootedAtPath: entry.folderPath)
                        }
                        Divider()
                        Button("Delete Skill\u{2026}", role: .destructive) { deletingSkill = entry }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)

            Divider()

            ScopeEnablementView(
                sets: savedSets,
                tagRegistry: tagRegistry,
                isEffectiveOn: { scope, parents in isSkillEffectiveOn(entry.id, scope: scope, parents: parents) },
                statusBadge: { scope, parents in skillStatusBadge(entry.id, scope: scope, parents: parents) },
                onToggle: { scope, parents, on in toggleSkill(entry.id, in: scope, parents: parents, enabled: on) }
            )
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    // MARK: Skill Scope Logic

    private func isSkillEffectiveOn(_ skillID: String, scope: ToolScope, parents: [ToolScope]) -> Bool {
        let eff = ToolScopes.effective(parents + [scope], sets: savedSets)
        return eff.skills.contains(skillID) && !eff.isOff(ToolKey.skill(skillID))
    }

    private func skillStatusBadge(_ skillID: String, scope: ToolScope, parents: [ToolScope]) -> ScopeEnablementView.ScopeBadgeInfo? {
        guard !parents.isEmpty else { return nil }
        let parentEff = ToolScopes.effective(parents, sets: savedSets)
        let parentOn = parentEff.skills.contains(skillID) && !parentEff.isOff(ToolKey.skill(skillID))
        let hereOn = isSkillEffectiveOn(skillID, scope: scope, parents: parents)
        if parentOn && hereOn { return .init(text: "Inherited", accent: false) }
        if parentOn && !hereOn { return .init(text: "Off here", accent: false) }
        if !parentOn && hereOn { return .init(text: "Enabled here", accent: true) }
        return nil
    }

    private func explicitSkillScopeCount(_ skillID: String) -> Int {
        savedSets.filter { key, set in
            key != ToolScope.chatterbox.key && set.skills.contains(skillID)
        }.count
    }

    private func reloadAll() {
        catalog.reload()
        savedSets = ToolScopes.load()
        tagRegistry = ContextTags.load()
        if desk.agents.isEmpty { desk.refresh() }
        Task.detached(priority: .utility) {
            let found = ToolDiscovery.discover(projectFolder: nil).filter { $0.kind == .skill }
            await MainActor.run { externalSkills = found }
        }
    }

    private func setGlobal(_ skillID: String, enabled: Bool) {
        toggleSkill(skillID, in: .chatterbox, parents: [], enabled: enabled)
    }

    private func toggleSkill(_ skillID: String, in scope: ToolScope, parents: [ToolScope], enabled: Bool) {
        var next = savedSets
        var set = next[scope.key] ?? ToolSet()
        let offKey = ToolKey.skill(skillID)
        let parentEff = parents.isEmpty ? EffectiveTools() : ToolScopes.effective(parents, sets: savedSets)
        let parentOn = parentEff.skills.contains(skillID) && !parentEff.isOff(offKey)
        if enabled {
            set.off.removeAll { $0 == offKey }
            if !parentOn {
                if !set.skills.contains(skillID) { set.skills.append(skillID) }
            } else {
                set.on.removeAll { $0 == offKey }
            }
        } else {
            set.skills.removeAll { $0 == skillID }
            set.skillAgents[skillID] = nil
            if parentOn {
                set.on.removeAll { $0 == offKey }
                if !set.off.contains(offKey) { set.off.append(offKey) }
            } else {
                set.off.removeAll { $0 == offKey }
            }
        }
        next[scope.key] = set
        do {
            try ToolScopes.save(next)
            savedSets = ToolScopes.load()
            errorMessage = nil
        } catch {
            errorMessage = "Couldn't save skill scope: \(error.localizedDescription)"
        }
    }

    private func commitNewCategory() {
        let clean = SkillCatalog.cleanCategory(newCategoryName)
        guard !clean.isEmpty else { return }
        do {
            try SkillCatalog.addCategory(clean)
            catalog.reload()
            showingAddCategory = false
            selectedFilter = .category(clean)
            statusBanner = "Added category \u{201C}\(clean)\u{201D}."
        } catch {
            errorMessage = "Couldn't add category: \(error.localizedDescription)"
        }
    }

    private func importFromPanel() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Import"
        panel.message = "Choose a skill folder (with SKILL.md) or a pack folder of skills to copy into \(SkillCatalog.directory.path)"
        guard panel.runModal() == .OK else { return }
        var total = 0
        var lastError: String?
        let targetCategory: [String] = {
            if case .category(let cat) = selectedFilter { return [cat] }
            return []
        }()
        for url in panel.urls {
            do {
                let imported = try SkillCatalog.importFolder(from: url, categories: targetCategory)
                total += imported.count
            } catch {
                lastError = error.localizedDescription
            }
        }
        catalog.reload()
        if total > 0 {
            statusBanner = "Imported \(total) skill\(total == 1 ? "" : "s") into \(SkillCatalog.directory.lastPathComponent)/."
            errorMessage = nil
        } else if let lastError {
            errorMessage = lastError
        }
    }

    private func importExternalSkills(_ items: [DiscoveredTool]) {
        var total = 0
        for item in items {
            let url = URL(fileURLWithPath: item.detail, isDirectory: true)
            if let imported = try? SkillCatalog.importFolder(from: url, categories: ["Core"]) {
                total += imported.count
            }
        }
        reloadAll()
        if total > 0 {
            statusBanner = "Imported \(total) external skill\(total == 1 ? "" : "s") into \(SkillCatalog.directory.lastPathComponent)/."
        }
    }

    private func deleteSkill(_ entry: SkillEntry) {
        do {
            try SkillCatalog.deleteSkill(id: entry.id)
            var next = ToolScopes.load()
            let offKey = ToolKey.skill(entry.id)
            for key in Array(next.keys) {
                next[key]?.skills.removeAll { $0 == entry.id }
                next[key]?.skillAgents[entry.id] = nil
                next[key]?.off.removeAll { $0 == offKey }
                next[key]?.on.removeAll { $0 == offKey }
            }
            try ToolScopes.save(next)
            savedSets = ToolScopes.load()
            catalog.reload()
            statusBanner = "Moved \u{201C}\(entry.name)\u{201D} to Trash."
        } catch {
            errorMessage = "Couldn't delete skill: \(error.localizedDescription)"
        }
    }
}

// MARK: - Assign Skill Across Scopes Popover

private struct SkillAssignmentsPopover: View {
    let entry: SkillEntry
    let sets: [String: ToolSet]
    let tagRegistry: ContextTagRegistry
    let onToggle: (ToolScope, Bool) -> Void

    @Environment(AppModel.self) private var model
    private var desk: DeskModel { .shared }
    @State private var filter = ""

    private var spaces: [(name: String, hubName: String, folder: String)] {
        let icons = SpaceIcons.shared
        var seen = Set<String>()
        var items: [(String, String, String)] = []
        for hub in model.activeHubs where hub.kind == .vertical {
            for spoke in hub.spokes where spoke.kind == .project {
                let norm = spoke.normalizedTarget
                guard seen.insert(norm).inserted else { continue }
                let key = SpaceIcons.key(studioID: nil, projectFolder: norm)
                let name = icons.name(forKey: key)
                    ?? spoke.trimmedLabel
                    ?? URL(fileURLWithPath: norm).lastPathComponent
                items.append((name, hub.name, norm))
            }
        }
        return items.sorted { $0.0.localizedCaseInsensitiveCompare($1.0) == .orderedAscending }
    }

    private func isOn(_ scope: ToolScope) -> Bool {
        sets[scope.key]?.skills.contains(entry.id) == true
    }

    private func matches(_ text: String) -> Bool {
        let q = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        return q.isEmpty || text.localizedCaseInsensitiveContains(q)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Assign \u{201C}\(entry.name)\u{201D}")
                .font(.headline)
            TextField("Filter scopes\u{2026}", text: $filter)
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)

            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if matches("All Sessions Global") {
                        section("Universal") {
                            scopeToggle("All Sessions (Global)", icon: "globe", scope: .chatterbox)
                        }
                    }

                    let tags = tagRegistry.activeTags.filter { matches($0.name) }
                    if !tags.isEmpty {
                        section("Playbooks") {
                            ForEach(tags) { tag in
                                scopeToggle(tag.name, icon: "books.vertical", scope: .tag(tag.id))
                            }
                        }
                    }

                    let hubs = model.activeHubs.filter { matches($0.name) }
                    if !hubs.isEmpty {
                        section("Hubs") {
                            ForEach(hubs) { hub in
                                scopeToggle(hub.name, icon: "atom", scope: .hub(hub.id))
                            }
                        }
                    }

                    let agents = desk.agents.filter { matches($0.name) }
                    if !agents.isEmpty {
                        section("Agents") {
                            ForEach(agents) { agent in
                                scopeToggle(agent.name, icon: "person.crop.circle", scope: .agent(agent.id))
                            }
                        }
                    }

                    let filteredSpaces = spaces.filter { matches($0.name) || matches($0.hubName) }
                    if !filteredSpaces.isEmpty {
                        section("Spaces") {
                            ForEach(filteredSpaces, id: \.folder) { space in
                                scopeToggle("\(space.name) (\(space.hubName))", icon: "folder", scope: .project(space.folder))
                            }
                        }
                    }
                }
                .padding(.vertical, 2)
            }
            .frame(maxHeight: 340)
        }
        .padding(14)
        .frame(width: 280)
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
            content()
        }
    }

    private func scopeToggle(_ label: String, icon: String, scope: ToolScope) -> some View {
        Toggle(isOn: Binding(
            get: { isOn(scope) },
            set: { onToggle(scope, $0) }
        )) {
            Label(label, systemImage: icon)
                .font(.callout)
                .lineLimit(1)
        }
        .toggleStyle(.checkbox)
    }
}

// MARK: - Create Skill Sheet

private struct SkillCreateSheet: View {
    let categories: [String]
    let onCreated: (SkillEntry, Bool) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var slug = ""
    @State private var slugEdited = false
    @State private var descriptionText = ""
    @State private var selectedCategories: Set<String> = []
    @State private var customCategory = ""
    @State private var bodyText = ""
    @State private var enableGlobally = false
    @State private var error: String?

    private var effectiveSlug: String {
        SkillCatalog.normalizeSlug(slugEdited ? slug : name)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("New Skill").font(.title3.weight(.semibold))
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Create") { create() }
                    .buttonStyle(.borderedProminent)
                    .disabled(effectiveSlug.isEmpty)
            }
            .padding(18)
            Divider()
            Form {
                TextField("Name", text: $name, prompt: Text("e.g. Brand Copywriter"))
                    .onChange(of: name) { _, newValue in
                        if !slugEdited { slug = SkillCatalog.normalizeSlug(newValue) }
                    }
                TextField("Folder slug", text: $slug, prompt: Text("brand-copywriter"))
                    .font(.body.monospaced())
                    .onChange(of: slug) { _, newValue in
                        if newValue != SkillCatalog.normalizeSlug(name) { slugEdited = true }
                    }
                TextField("Description", text: $descriptionText, prompt: Text("When agents should use this skill"))

                Section("Categories") {
                    FlowCategoryPicker(
                        categories: categories,
                        selected: $selectedCategories,
                        customCategory: $customCategory
                    )
                }

                Section("Instructions (SKILL.md)") {
                    TextEditor(text: $bodyText)
                        .font(.system(.callout, design: .monospaced))
                        .frame(minHeight: 140)
                }

                Toggle("Enable globally for all sessions", isOn: $enableGlobally)

                if let error {
                    Text(error).foregroundStyle(.orange).font(.caption)
                }
            }
            .formStyle(.grouped)
        }
        .frame(width: 540, height: 560)
    }

    private func create() {
        var cats = Array(selectedCategories).sorted()
        let extra = SkillCatalog.cleanCategory(customCategory)
        if !extra.isEmpty && !cats.contains(where: { $0.caseInsensitiveCompare(extra) == .orderedSame }) {
            cats.append(extra)
        }
        do {
            let entry = try SkillCatalog.createSkill(
                slug: effectiveSlug,
                name: name,
                description: descriptionText,
                categories: cats,
                body: bodyText
            )
            onCreated(entry, enableGlobally)
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

// MARK: - Edit Skill Metadata Sheet

private struct SkillMetadataEditorSheet: View {
    let entry: SkillEntry
    let allCategories: [String]
    let onSaved: () -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var displayName: String
    @State private var summary: String
    @State private var selectedCategories: Set<String>
    @State private var customCategory = ""
    @State private var error: String?

    init(entry: SkillEntry, allCategories: [String], onSaved: @escaping () -> Void) {
        self.entry = entry
        self.allCategories = allCategories
        self.onSaved = onSaved
        let meta = SkillCatalog.loadStore().skills[entry.id]
        _displayName = State(initialValue: meta?.displayName ?? "")
        _summary = State(initialValue: meta?.summary ?? "")
        _selectedCategories = State(initialValue: Set(entry.categories))
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.name).font(.title3.weight(.semibold))
                    Text(entry.id).font(.caption.monospaced()).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save") { save() }
                    .buttonStyle(.borderedProminent)
            }
            .padding(18)
            Divider()
            Form {
                Section("Categories") {
                    FlowCategoryPicker(
                        categories: allCategories,
                        selected: $selectedCategories,
                        customCategory: $customCategory
                    )
                }
                Section("Optional Display Overrides") {
                    TextField("Display name", text: $displayName, prompt: Text("Leave blank to use SKILL.md"))
                    TextField("Short summary", text: $summary, prompt: Text("Leave blank to use SKILL.md description"))
                }
                if let error {
                    Text(error).foregroundStyle(.orange).font(.caption)
                }
            }
            .formStyle(.grouped)
        }
        .frame(width: 480, height: 420)
    }

    private func save() {
        var cats = Array(selectedCategories).sorted()
        let extra = SkillCatalog.cleanCategory(customCategory)
        if !extra.isEmpty && !cats.contains(where: { $0.caseInsensitiveCompare(extra) == .orderedSame }) {
            cats.append(extra)
        }
        do {
            try SkillCatalog.updateMetadata(
                id: entry.id,
                categories: cats,
                displayName: displayName,
                summary: summary
            )
            onSaved()
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

private struct FlowCategoryPicker: View {
    let categories: [String]
    @Binding var selected: Set<String>
    @Binding var customCategory: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 110), spacing: 6)], alignment: .leading, spacing: 6) {
                ForEach(categories, id: \.self) { cat in
                    let isOn = selected.contains(cat)
                    Button {
                        if isOn { selected.remove(cat) } else { selected.insert(cat) }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: isOn ? "checkmark.circle.fill" : "circle")
                                .font(.caption2)
                            Text(cat)
                                .font(.caption)
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .foregroundStyle(isOn ? Color.accentColor : .primary)
                        .background(
                            RoundedRectangle(cornerRadius: 6)
                                .fill(isOn ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.06))
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            TextField("Add new category\u{2026}", text: $customCategory)
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
        }
    }
}

// MARK: - Shared Skill Picker Sheet (used in ToolsPanel for any scope)

struct SkillPickerSheet: View {
    let scopeTitle: String
    let inherited: [String: String] // skillID -> source scope label
    @State var selected: Set<String>
    let onApply: (Set<String>) -> Void

    @Environment(\.dismiss) private var dismiss
    private var catalog: SkillCatalogModel { .shared }
    @State private var searchText = ""
    @State private var selectedCategory: String? = nil

    private var filteredEntries: [SkillEntry] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        return catalog.entries.filter { entry in
            if let cat = selectedCategory {
                guard entry.categories.contains(where: { $0.caseInsensitiveCompare(cat) == .orderedSame }) else { return false }
            }
            guard !q.isEmpty else { return true }
            return entry.name.localizedCaseInsensitiveContains(q)
                || entry.id.localizedCaseInsensitiveContains(q)
                || entry.description.localizedCaseInsensitiveContains(q)
                || entry.categories.contains(where: { $0.localizedCaseInsensitiveContains(q) })
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Select Skills").font(.title3.weight(.semibold))
                    Text("Adding to \(scopeTitle)").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save (\(selected.count))") {
                    onApply(selected)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(16)

            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").font(.caption).foregroundStyle(.secondary)
                    TextField("Filter skills\u{2026}", text: $searchText)
                        .textFieldStyle(.plain)
                        .font(.callout)
                    if !searchText.isEmpty {
                        Button { searchText = "" } label: {
                            Image(systemName: "xmark.circle.fill").font(.caption).foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.06)))

                if let cat = selectedCategory {
                    let catIDs = Set(filteredEntries.map(\.id))
                    let allSelected = !catIDs.isEmpty && catIDs.isSubset(of: selected)
                    Button(allSelected ? "Deselect \(cat)" : "Select all \(cat) (\(catIDs.count))") {
                        if allSelected {
                            selected.subtract(catIDs)
                        } else {
                            selected.formUnion(catIDs)
                        }
                    }
                    .controlSize(.small)
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 8)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    categoryButton("All", active: selectedCategory == nil) { selectedCategory = nil }
                    ForEach(catalog.categories, id: \.self) { cat in
                        categoryButton(cat, active: selectedCategory == cat) { selectedCategory = cat }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 10)
            }

            Divider()

            if catalog.entries.isEmpty {
                VStack(spacing: 8) {
                    Text("No skills in \(SkillCatalog.directory.lastPathComponent)/ yet.")
                        .foregroundStyle(.secondary)
                    Text("Open Settings \u{2192} Skills to create or import skills.")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(filteredEntries) { entry in
                        let isSelected = selected.contains(entry.id)
                        let inheritedFrom = inherited[entry.id]
                        HStack(alignment: .top, spacing: 10) {
                            Toggle("", isOn: Binding(
                                get: { isSelected },
                                set: { on in
                                    if on { selected.insert(entry.id) } else { selected.remove(entry.id) }
                                }
                            ))
                            .labelsHidden()
                            .toggleStyle(.checkbox)
                            .padding(.top, 2)

                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(entry.name).font(.callout.weight(.medium))
                                    Text(entry.id).font(.caption2.monospaced()).foregroundStyle(.secondary)
                                    ForEach(entry.categories, id: \.self) { cat in
                                        Text(cat)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(Capsule().fill(Color.primary.opacity(0.07)))
                                    }
                                }
                                if !entry.description.isEmpty {
                                    Text(entry.description)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                }
                            }
                            Spacer(minLength: 6)
                            if let inheritedFrom {
                                Text("Inherited \u{00B7} \(inheritedFrom)")
                                    .font(.caption2)
                                    .foregroundStyle(Color.accentColor)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Capsule().fill(Color.accentColor.opacity(0.12)))
                            }
                        }
                        .contentShape(Rectangle())
                        .onTapGesture {
                            if isSelected { selected.remove(entry.id) } else { selected.insert(entry.id) }
                        }
                    }
                }
                .listStyle(.inset)
            }
        }
        .frame(width: 580, height: 540)
        .onAppear { catalog.reload() }
    }

    private func categoryButton(_ label: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.caption.weight(active ? .semibold : .medium))
                .foregroundStyle(active ? Color.white : .primary)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(Capsule().fill(active ? Color.accentColor : Color.primary.opacity(0.07)))
        }
        .buttonStyle(.plain)
    }
}
