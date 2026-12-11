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
    @State private var statusMessage: String?

    private var activeTags: [ContextTag] { registry.activeTags }

    private var projectItems: [(name: String, folder: String)] {
        var byNorm: [String: (String, String)] = [:]
        for session in model.sidebarProjects {
            guard let folder = session.record.projectFolder else { continue }
            let norm = RuntimePaths.normalize(folder)
            byNorm[norm] = (session.projectName, norm)
        }
        for folder in registry.projectTags.keys {
            let norm = RuntimePaths.normalize(folder)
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
                    Text("No Context Tags registered yet. Add a tag or scan your Tags folder to bind playbooks, tools, and secrets to specific crafts like #wordpress, #oxygen, or #ios-app.")
                        .foregroundStyle(.secondary)
                }
                ForEach(activeTags) { tag in
                    HStack(spacing: 10) {
                        Image(systemName: "tag")
                            .foregroundStyle(Color.accentColor)
                            .frame(width: 18)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text("#\(tag.id)").font(.callout.monospaced().weight(.semibold))
                                Text(tag.name).font(.callout).foregroundStyle(.secondary)
                                if tag.isHubSurface {
                                    Text("Hub")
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
                        Button("CONTEXT.md") {
                            tag.ensureFolderAndContextFile()
                            NSWorkspace.shared.open(URL(fileURLWithPath: tag.contextFile))
                        }
                        .help("Open \(tag.contextFile)")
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
                        .help("Remove #\(tag.id) from registry")
                        .accessibilityLabel("Remove \(tag.name)")
                    }
                }
                HStack {
                    Button("Scan Tags Folder") { importFromDisk() }
                        .help("Import any tag folders found in \(RuntimePaths.tagsDirectory.path)")
                    Spacer()
                    Button("Add Context Tag\u{2026}") {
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
                Text("Curated Context Tags")
            } footer: {
                Text("Sessions with a Context Tag receive a one-line pointer to its CONTEXT.md shelf, plus any tools (Settings → Tools) and secrets (Settings → Secrets) scoped to that tag. Ad-hoc tags on individual chats stay plain filter pills.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if !activeTags.isEmpty {
                Section {
                    if model.activeStudios.isEmpty {
                        Text("No Studios yet.").foregroundStyle(.secondary)
                    }
                    ForEach(model.activeStudios) { studio in
                        assignmentRow(
                            title: studio.name,
                            icon: "paintpalette",
                            assigned: Set((studio.tags ?? []).map(ContextTag.normalizeSlug))
                        ) { slug in
                            toggleStudioTag(slug, studioID: studio.id)
                        }
                    }
                } header: {
                    Text("Studio Assignments")
                }

                Section {
                    if projectItems.isEmpty {
                        Text("No projects yet.").foregroundStyle(.secondary)
                    }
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
                    Text("Project Assignments")
                }
            }

            Section {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Built-in Capabilities Shelf")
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
                Text("L3 Built-in Manuals")
            } footer: {
                Text("Chatterbox keeps CLI manuals (Desk, Agent Browser, Sidequests, Snippets, PC Errands, Work Threads) on disk here and sends only a compact catalog at launch.")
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
        .alert("Remove #\(removing?.id ?? "")?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } })) {
            Button("Remove", role: .destructive) {
                if let tag = removing {
                    removeTag(tag)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Removes #\(removing?.id ?? "") from ContextTags.json and unassigns it from Projects and Studios. The folder on disk is kept intact.")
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
            statusMessage = "Imported \(added) Context Tag\(added == 1 ? "" : "s") from \(RuntimePaths.tagsDirectory.path)."
        } else if found.isEmpty {
            statusMessage = "No tag folders found in \(RuntimePaths.tagsDirectory.path)."
        } else {
            statusMessage = "All \(found.count) tag folder\(found.count == 1 ? "" : "s") on disk are already registered."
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
                            Text("#\(tag.id)")
                                .font(.caption.monospaced())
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

                Section("Hub Surface (Phase 2/3)") {
                    Toggle("Also show as a Tag-Backed Hub", isOn: $isHubSurface)
                    if isHubSurface {
                        TextField("Hub title", text: $hubTitle, prompt: Text("iPhone Apps"))
                    }
                }

                if isDuplicate {
                    Text("A Context Tag named #\(normalizedSlug) already exists.")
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
