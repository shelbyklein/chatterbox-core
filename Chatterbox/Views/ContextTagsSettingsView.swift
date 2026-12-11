import AppKit
import SwiftUI

/// Settings → Context Tags: manage curated horizontal Context Tags (`#wordpress`, `#oxygen`,
/// `#ios-app`, `#meta-ads`) backed by Markdown shelves in `~/Chatterbox/Tags/<slug>/CONTEXT.md`,
/// and assign them to Studios and Projects.
struct ContextTagsSettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var registry = ContextTags.load()
    @State private var editing: ContextTag?
    @State private var isEditingNew = false
    @State private var removing: ContextTag?
    @State private var editingMarkdownFile: EditableMarkdownFile?
    @State private var editingToolsTag: ContextTag?
    @State private var statusMessage: String?

    private var activeTags: [ContextTag] { registry.activeTags }

    private struct HubSpaceGroup: Identifiable {
        let id: UUID
        let hubName: String
        let spaces: [(name: String, folder: String, icon: String)]
    }

    private var hubSpaceGroups: [HubSpaceGroup] {
        let icons = SpaceIcons.shared
        return model.activeHubs
            .filter { $0.kind == .vertical }
            .compactMap { hub in
                var seen: Set<String> = []
                let items: [(name: String, folder: String, icon: String)] = hub.spokes.compactMap { spoke in
                    guard spoke.kind == .project else { return nil }
                    let norm = spoke.normalizedTarget
                    guard seen.insert(norm).inserted else { return nil }
                    let key = SpaceIcons.key(studioID: nil, projectFolder: norm)
                    let name = icons.name(forKey: key)
                        ?? spoke.trimmedLabel
                        ?? URL(fileURLWithPath: norm).lastPathComponent
                    let icon = icons.symbol(forKey: key) ?? "folder"
                    return (name: name, folder: norm, icon: icon)
                }
                guard !items.isEmpty else { return nil }
                return HubSpaceGroup(id: hub.id, hubName: hub.name, spaces: items)
            }
    }

    private var hubOwnedFolders: Set<String> {
        Set(hubSpaceGroups.flatMap { $0.spaces.map(\.folder) })
    }

    private var projectItems: [(name: String, folder: String)] {
        let owned = hubOwnedFolders
        var byNorm: [String: (String, String)] = [:]
        for session in model.sidebarProjects {
            guard let folder = session.record.projectFolder else { continue }
            let norm = RuntimePaths.normalize(folder)
            guard !owned.contains(norm) else { continue }
            byNorm[norm] = (session.projectName, norm)
        }
        for folder in registry.projectTags.keys {
            let norm = RuntimePaths.normalize(folder)
            guard !owned.contains(norm) else { continue }
            if byNorm[norm] == nil {
                byNorm[norm] = (URL(fileURLWithPath: norm).lastPathComponent, norm)
            }
        }
        return byNorm.values.sorted { $0.0.localizedCaseInsensitiveCompare($1.0) == .orderedAscending }
    }

    var body: some View {
        Form {
            Section {
                if activeTags.isEmpty {
                    Text("No Playbooks yet. Add a Playbook or scan your Playbooks folder to bundle instructions, tools, and secrets for crafts like WordPress, Oxygen, or iOS App.")
                        .foregroundStyle(.secondary)
                }
                ForEach(activeTags) { tag in
                    HStack(spacing: 10) {
                        Image(systemName: "books.vertical")
                            .foregroundStyle(Color.accentColor)
                            .frame(width: 18)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(tag.name).font(.callout.weight(.semibold))
                                Text(tag.id).font(.caption.monospaced()).foregroundStyle(.secondary)
                                if tag.isHubSurface {
                                    Text("By Playbook")
                                        .font(.caption2.weight(.medium))
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(Capsule().fill(Color.accentColor.opacity(0.16)))
                                        .foregroundStyle(Color.accentColor)
                                }
                            }
                            if !tag.trimmedSummary.isEmpty {
                                Text(tag.trimmedSummary)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                            Text(tag.contextFile)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        Spacer()
                        Button("Skills & Tools") {
                            editingToolsTag = tag
                        }
                        .help("Choose Skills and MCP servers for \(tag.name)")
                        Button("CONTEXT.md") {
                            tag.ensureFolderAndContextFile()
                            editingMarkdownFile = EditableMarkdownFile(
                                title: "\(tag.name) · CONTEXT.md",
                                subtitle: "Playbook guide (#\(tag.id))",
                                path: tag.contextFile
                            )
                        }
                        .help("Edit \(tag.contextFile)")
                        Button {
                            tag.ensureFolderAndContextFile()
                            NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: tag.folder)
                        } label: {
                            Image(systemName: "folder")
                        }
                        .buttonStyle(.borderless)
                        .help("Reveal folder in Finder")
                        Button("Edit") {
                            isEditingNew = false
                            editing = tag
                        }
                        Button(role: .destructive) {
                            removing = tag
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.borderless)
                        .help("Remove \(tag.name) Playbook")
                        .accessibilityLabel("Remove \(tag.name)")
                    }
                }
                HStack {
                    Button("Scan Playbooks Folder") { importFromDisk() }
                        .help("Import any Playbook folders found in \(RuntimePaths.tagsDirectory.path)")
                    Spacer()
                    Button("Add Playbook\u{2026}") {
                        isEditingNew = true
                        editing = ContextTag(id: "", name: "", folder: "")
                    }
                }
                if let statusMessage {
                    Text(statusMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Playbooks")
            } footer: {
                Text("Sessions using a Playbook get a pointer to its CONTEXT.md guide plus any tools (Settings → Tools) and secrets (Settings → Secrets) scoped to that Playbook.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if !activeTags.isEmpty {
                ForEach(hubSpaceGroups) { group in
                    Section {
                        ForEach(group.spaces, id: \.folder) { space in
                            assignmentRow(
                                title: space.name,
                                icon: space.icon,
                                assigned: Set(registry.slugs(forProject: space.folder))
                            ) { slug in
                                registry.toggleTag(slug, forProject: space.folder)
                                saveRegistry()
                            }
                        }
                    } header: {
                        Label(group.hubName, systemImage: "atom")
                    }
                }

                if !projectItems.isEmpty {
                    Section {
                        ForEach(projectItems, id: \.folder) { project in
                            assignmentRow(
                                title: project.name,
                                icon: "folder",
                                assigned: Set(registry.slugs(forProject: project.folder))
                            ) { slug in
                                registry.toggleTag(slug, forProject: project.folder)
                                saveRegistry()
                            }
                        }
                    } header: {
                        Text("Standalone Projects")
                    }
                }
            }

            Section {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Built-in Tool Guides")
                        Text(RuntimePaths.capabilitiesDirectory.path)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer()
                    Button("Reveal in Finder") {
                        let dir = Prompts.ensureCapabilitiesShelf()
                        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: dir.path)
                    }
                }
            } header: {
                Text("Built-in Guides")
            } footer: {
                Text("Chatterbox keeps its CLI guides (Desk, Agent Browser, Sidequests, Snippets, PC Errands, Work Threads) on disk here so agents read them only when needed.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(WideFormStyle())
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            registry = ContextTags.load()
        }
        .sheet(item: $editing) { tag in
            ContextTagEditor(tag: tag, isNew: isEditingNew, existingSlugs: Set(registry.tags.map(\.id))) { saved in
                saved.ensureFolderAndContextFile()
                registry.upsert(saved)
                saveRegistry()
                statusMessage = "Saved #\(saved.id)."
            }
        }
        .sheet(item: $editingMarkdownFile) { file in
            MarkdownFileEditorSheet(file: file)
        }
        .sheet(item: $editingToolsTag) { tag in
            ToolsSheet(
                scope: .tag(tag.id),
                folder: tag.folder,
                name: "\(tag.name) Playbook",
                parentScopes: [.chatterbox]
            )
            .environment(model)
        }
        .alert("Remove \(removing?.name ?? "") Playbook?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } })) {
            Button("Remove", role: .destructive) {
                if let tag = removing {
                    removeTag(tag)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Removes \(removing?.name ?? "") from your Playbooks list and unassigns it from Projects. Its folder on disk is kept intact.")
        }
    }

    private func assignmentRow(title: String, icon: String, assigned: Set<String>, onToggle: @escaping (String) -> Void) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: icon).foregroundStyle(.secondary).frame(width: 16)
                Text(title).font(.callout.weight(.medium))
            }
            FlowTagChips(tags: activeTags, assigned: assigned, onToggle: onToggle)
        }
        .padding(.vertical, 2)
    }

    private func toggleStudioTag(_ slug: String, studioID: UUID) {
        guard let i = model.studios.firstIndex(where: { $0.id == studioID }) else { return }
        var current = Set((model.studios[i].tags ?? []).map(ContextTag.normalizeSlug))
        if current.contains(slug) { current.remove(slug) } else { current.insert(slug) }
        let sorted = Array(current).sorted()
        model.studios[i].tags = sorted.isEmpty ? nil : sorted
        model.saveStudios()
    }

    private func removeTag(_ tag: ContextTag) {
        registry.removeTag(tag.id)
        saveRegistry()
        var studiosChanged = false
        for i in model.studios.indices {
            if let st = model.studios[i].tags {
                let next = st.filter { ContextTag.normalizeSlug($0) != tag.id }
                if next.count != st.count {
                    model.studios[i].tags = next.isEmpty ? nil : next
                    studiosChanged = true
                }
            }
        }
        if studiosChanged { model.saveStudios() }
        statusMessage = "Removed #\(tag.id) from registry (files on disk kept)."
    }

    private func importFromDisk() {
        let found = ContextTags.discoverOnDisk()
        var added = 0
        for candidate in found where !registry.tags.contains(where: { $0.id == candidate.id }) {
            registry.upsert(candidate)
            added += 1
        }
        if added > 0 {
            saveRegistry()
            statusMessage = "Imported \(added) Playbook\(added == 1 ? "" : "s") from \(RuntimePaths.tagsDirectory.path)."
        } else if found.isEmpty {
            statusMessage = "No Playbook folders found in \(RuntimePaths.tagsDirectory.path)."
        } else {
            statusMessage = "All \(found.count) Playbook folder\(found.count == 1 ? "" : "s") on disk are already registered."
        }
    }

    private func saveRegistry() {
        do {
            try ContextTags.save(registry)
        } catch {
            statusMessage = "Couldn't save ContextTags.json: \(error.localizedDescription)"
        }
    }
}

private struct FlowTagChips: View {
    let tags: [ContextTag]
    let assigned: Set<String>
    let onToggle: (String) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(tags) { tag in
                    let isOn = assigned.contains(tag.id)
                    Button {
                        onToggle(tag.id)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: isOn ? "checkmark.circle.fill" : "plus.circle")
                                .font(.caption2)
                            Text(tag.name)
                                .font(.caption)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            Capsule().fill(isOn ? Color.accentColor.opacity(0.2) : Color.primary.opacity(0.06))
                        )
                        .overlay(
                            Capsule().strokeBorder(isOn ? Color.accentColor.opacity(0.6) : Color.primary.opacity(0.12), lineWidth: 1)
                        )
                        .foregroundStyle(isOn ? Color.accentColor : .secondary)
                    }
                    .buttonStyle(.plain)
                    .help(tag.trimmedSummary.isEmpty ? tag.name : "\(tag.name) — \(tag.trimmedSummary)")
                }
            }
        }
    }
}

private struct ContextTagEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var slug: String
    @State private var summary: String
    @State private var folder: String
    @State private var isHubSurface: Bool
    @State private var hubTitle: String
    @State private var slugEdited = false
    @State private var folderEdited = false
    let isNew: Bool
    let existingSlugs: Set<String>
    let onSave: (ContextTag) -> Void

    init(tag: ContextTag, isNew: Bool, existingSlugs: Set<String>, onSave: @escaping (ContextTag) -> Void) {
        _name = State(initialValue: tag.name)
        _slug = State(initialValue: tag.id)
        _summary = State(initialValue: tag.summary ?? "")
        _folder = State(initialValue: tag.folder)
        _isHubSurface = State(initialValue: tag.isHubSurface)
        _hubTitle = State(initialValue: tag.hubTitle ?? "")
        self.isNew = isNew
        self.existingSlugs = existingSlugs
        self.onSave = onSave
    }

    private var normalizedSlug: String { ContextTag.normalizeSlug(slug) }
    private var resolvedFolder: String {
        let trimmed = folder.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        return RuntimePaths.tagsDirectory.appendingPathComponent(normalizedSlug, isDirectory: true).path
    }
    private var isDuplicate: Bool { isNew && existingSlugs.contains(normalizedSlug) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Form {
                Section {
                    TextField("Name", text: $name, prompt: Text("WordPress"))
                        .onChange(of: name) { _, next in
                            if isNew, !slugEdited {
                                slug = ContextTag.normalizeSlug(next)
                                if !folderEdited {
                                    folder = slug.isEmpty ? "" : RuntimePaths.tagsDirectory.appendingPathComponent(slug, isDirectory: true).path
                                }
                            }
                        }
                    TextField("Slug", text: $slug, prompt: Text("wordpress"))
                        .disabled(!isNew)
                        .onChange(of: slug) { _, next in
                            slugEdited = true
                            let norm = ContextTag.normalizeSlug(next)
                            if isNew, !folderEdited {
                                folder = norm.isEmpty ? "" : RuntimePaths.tagsDirectory.appendingPathComponent(norm, isDirectory: true).path
                            }
                        }
                    TextField("One-line summary", text: $summary, prompt: Text("SKD Studio CLI, server map, safe pull/push rules"), axis: .vertical)
                        .lineLimit(1...3)
                    TextField("Shelf folder", text: $folder, prompt: Text(RuntimePaths.tagsDirectory.appendingPathComponent("slug").path))
                        .onChange(of: folder) { _, _ in folderEdited = true }
                } footer: {
                    Text("Chatterbox points tagged sessions at `\(resolvedFolder)/CONTEXT.md`.")
                        .font(.caption).foregroundStyle(.secondary)
                }

                Section("Hubs") {
                    Toggle("Show under By Playbook in Hubs", isOn: $isHubSurface)
                    if isHubSurface {
                        TextField("Title in Hubs", text: $hubTitle, prompt: Text("WordPress Sites"))
                    }
                }

                if isDuplicate {
                    Text("A Playbook with id \(normalizedSlug) already exists.")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
            .formStyle(WideFormStyle())

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(isNew ? "Add" : "Save") {
                    let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
                    let trimmedSummary = summary.trimmingCharacters(in: .whitespacesAndNewlines)
                    let trimmedHubTitle = hubTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                    let saved = ContextTag(
                        id: normalizedSlug,
                        name: trimmedName.isEmpty ? normalizedSlug : trimmedName,
                        folder: resolvedFolder,
                        summary: trimmedSummary.isEmpty ? nil : trimmedSummary,
                        isHubSurface: isHubSurface,
                        hubTitle: trimmedHubTitle.isEmpty ? nil : trimmedHubTitle
                    )
                    onSave(saved)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(normalizedSlug.isEmpty || isDuplicate)
            }
            .padding(16)
        }
        .frame(width: 480, height: 420)
    }
}
