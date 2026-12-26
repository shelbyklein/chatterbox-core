import SwiftUI

/// Manage Secrets & Accounts stored in the Mac's Keychain from the phone.
/// Write-only: secret values are never sent back to the phone.
struct MobileSecretsView: View {
    @Environment(MobileStore.self) private var store
    @State private var response: Companion.SecretsResponse?
    @State private var problem: String?
    @State private var editing: EditorTarget?
    @State private var removing: Companion.SecretItem?

    private enum EditorTarget: Identifiable {
        case add
        case edit(Companion.SecretItem)
        var id: String {
            switch self {
            case .add: "add"
            case .edit(let item): item.id.uuidString
            }
        }
    }

    var body: some View {
        List {
            if let problem {
                Section {
                    Label(problem, systemImage: "wifi.exclamationmark")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                }
            }
            if let response {
                Section {
                    if response.secrets.isEmpty {
                        Text("No secrets yet. Add an API key, token, or account login — saved directly to your Mac's Keychain and available to sessions without exposing the value.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    ForEach(response.secrets) { item in
                        Button { editing = .edit(item) } label: {
                            row(item, response: response)
                        }
                        .tint(.primary)
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            // Not .destructive, which slides the row away before you've confirmed.
                            Button { removing = item } label: {
                                Label("Delete", systemImage: "trash")
                            }
                            .tint(.red)
                        }
                    }
                } footer: {
                    Text("Values stay in your Mac's Keychain and are never shown again. Secrets saved here are immediately available to background sessions and agent-browser.")
                }
            } else if problem == nil {
                Section {
                    ProgressView().frame(maxWidth: .infinity)
                }
            }
        }
        .navigationTitle("Secrets")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { editing = .add } label: {
                    Label("Add Secret", systemImage: "plus")
                }
                .disabled(response == nil)
                .accessibilityIdentifier("secrets-add")
            }
        }
        .refreshable { await load() }
        .task { await load() }
        .sheet(item: $editing) { target in
            MobileSecretEditorSheet(
                existing: {
                    if case .edit(let item) = target { return item }
                    return nil
                }(),
                projects: response?.projects ?? [],
                studios: response?.studios ?? []
            ) { updated in
                response = updated
                problem = nil
            }
            .environment(store)
        }
        .alert("Delete \(removing?.name ?? "")?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } })) {
            Button("Delete", role: .destructive) {
                if let item = removing { delete(item) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Deletes $\(removing?.variable ?? "") from your Mac's Keychain. Sessions lose it with their next message.")
        }
    }

    @ViewBuilder
    private func row(_ item: Companion.SecretItem, response: Companion.SecretsResponse) -> some View {
        HStack(spacing: 12) {
            Image(systemName: item.isAccount ? "person.badge.key" : "key")
                .foregroundStyle(item.hasValue ? Color.secondary : Color.orange)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(item.name).font(.body.weight(.medium)).lineLimit(1)
                    if !item.hasValue {
                        Text("Needs access")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Color.orange.opacity(0.16), in: Capsule())
                            .foregroundStyle(.orange)
                    }
                }
                Text("$\(item.variable)\(item.isAccount ? " \u{00B7} \(item.username)" : "") \u{00B7} \(scopeSummary(item, response: response))")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if !item.note.isEmpty {
                    Text(item.note)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 4)
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 2)
    }

    private func scopeSummary(_ item: Companion.SecretItem, response: Companion.SecretsResponse) -> String {
        if item.isEverywhere { return "all sessions" }
        let projectNames = item.projects.map { folder in
            response.projects.first(where: { $0.folder == folder })?.name ?? URL(fileURLWithPath: folder).lastPathComponent
        }
        let studioNames = item.studios.map { id in
            response.studios.first(where: { $0.id == id }).map { "\($0.name) Studio" } ?? "a removed Studio"
        }
        return (projectNames + studioNames).joined(separator: ", ")
    }

    private func load() async {
        do {
            response = try await store.secrets()
            problem = nil
        } catch let error as MobileError where error.status == 404 {
            problem = "Update Chatterbox on your Mac to manage Secrets from your phone."
        } catch {
            problem = error.localizedDescription
        }
    }

    private func delete(_ item: Companion.SecretItem) {
        Task {
            do {
                response = try await store.deleteSecret(item.id)
                problem = nil
            } catch {
                problem = error.localizedDescription
            }
        }
    }
}

private struct MobileSecretEditorSheet: View {
    @Environment(MobileStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    let existing: Companion.SecretItem?
    let projects: [Companion.SecretsResponse.ProjectOption]
    let studios: [Companion.SecretsResponse.StudioOption]
    let onSaved: (Companion.SecretsResponse) -> Void

    @State private var isAccount = false
    @State private var name = ""
    @State private var variable = ""
    @State private var username = ""
    @State private var value = ""
    @State private var note = ""
    @State private var everywhere = true
    @State private var selectedProjects: Set<String> = []
    @State private var selectedStudios: Set<UUID> = []
    @State private var variableEdited = false
    @State private var saving = false
    @State private var confirmingDelete = false
    @State private var error: String?

    private var isNew: Bool { existing == nil }

    private var canSave: Bool {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedVar = variable.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let hasScope = everywhere || !selectedProjects.isEmpty || !selectedStudios.isEmpty
        let hasRequiredValue = !isNew || !value.isEmpty
        return !saving && !trimmedName.isEmpty && Companion.SecretItem.isValidVariable(trimmedVar) && hasRequiredValue && hasScope
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Kind", selection: $isAccount) {
                        Text("API key or token").tag(false)
                        Text("Account").tag(true)
                    }
                    .pickerStyle(.segmented)
                    TextField("Name", text: $name, prompt: Text(isAccount ? "ReviewStudio" : "Stripe test key"))
                        .onChange(of: name) { _, updated in
                            if !variableEdited { variable = Companion.SecretItem.variableName(from: updated) }
                        }
                    TextField("Variable", text: Binding(
                        get: { variable },
                        set: { variable = $0.uppercased(); variableEdited = true }
                    ), prompt: Text(isAccount ? "REVIEWSTUDIO" : "STRIPE_TEST_KEY"))
                        .font(.body.monospaced())
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                    if isAccount {
                        TextField("Username or email", text: $username, prompt: Text("you@example.com"))
                            .textContentType(.username)
                            .keyboardType(.emailAddress)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                    SecureField(isAccount ? "Password" : "Value", text: $value,
                                prompt: Text(isNew ? "Paste or autofill" : "Leave blank to keep saved"))
                        .textContentType(isAccount ? .password : .none)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("What it's for", text: $note, prompt: Text("Shown to agents (optional)"), axis: .vertical)
                        .lineLimit(1...3)
                } footer: {
                    let varLabel = variable.isEmpty ? "NAME" : variable
                    let envNote = isAccount
                        ? "Agents get $\(varLabel) (password) and $\(varLabel)_USER (username)."
                        : "Agents get it as $\(varLabel)."
                    if let existing, !existing.hasValue {
                        Text("\(envNote) Entering the value here grants the Mac's background service immediate access.")
                    } else {
                        Text(envNote)
                    }
                }

                Section("Available to") {
                    Toggle("All sessions", isOn: $everywhere)
                    if !everywhere {
                        if !projects.isEmpty {
                            Text("Projects").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            ForEach(projects) { project in
                                Toggle(project.name, isOn: Binding(
                                    get: { selectedProjects.contains(project.folder) },
                                    set: { on in
                                        if on { selectedProjects.insert(project.folder) } else { selectedProjects.remove(project.folder) }
                                    }
                                ))
                            }
                        }
                        if !studios.isEmpty {
                            Text("Studios").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            ForEach(studios) { studio in
                                Toggle(studio.name, isOn: Binding(
                                    get: { selectedStudios.contains(studio.id) },
                                    set: { on in
                                        if on { selectedStudios.insert(studio.id) } else { selectedStudios.remove(studio.id) }
                                    }
                                ))
                            }
                        }
                        if projects.isEmpty && studios.isEmpty {
                            Text("No projects or Studios yet.").foregroundStyle(.secondary)
                        }
                    }
                }

                if let error {
                    Section {
                        Text(error).font(.footnote).foregroundStyle(.orange)
                    }
                }

                if existing != nil {
                    Section {
                        Button("Delete Secret", role: .destructive) { confirmingDelete = true }
                            .frame(maxWidth: .infinity)
                            .disabled(saving)
                            .accessibilityIdentifier("secret-delete")
                    }
                }
            }
            .alert("Delete \(existing?.name ?? "")?", isPresented: $confirmingDelete) {
                Button("Delete", role: .destructive) { delete() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Deletes $\(existing?.variable ?? "") from your Mac's Keychain. Sessions lose it with their next message.")
            }
            .navigationTitle(isNew ? "Add Secret" : "Edit Secret")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isNew ? "Add" : "Save") { save() }
                        .disabled(!canSave)
                        .accessibilityIdentifier("secret-save")
                }
            }
            .onAppear {
                if let existing {
                    isAccount = existing.isAccount
                    name = existing.name
                    variable = existing.variable
                    username = existing.username
                    note = existing.note
                    everywhere = existing.isEverywhere
                    selectedProjects = Set(existing.projects)
                    selectedStudios = Set(existing.studios)
                    variableEdited = true
                }
            }
        }
    }

    private func delete() {
        guard let existing, !saving else { return }
        saving = true
        error = nil
        Task {
            defer { saving = false }
            do {
                onSaved(try await store.deleteSecret(existing.id))
                dismiss()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func save() {
        guard canSave else { return }
        saving = true
        error = nil
        let request = Companion.SecretSaveRequest(
            id: existing?.id,
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            variable: variable.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
            note: note.trimmingCharacters(in: .whitespacesAndNewlines),
            username: isAccount ? username.trimmingCharacters(in: .whitespacesAndNewlines) : "",
            value: value.isEmpty ? nil : value,
            projects: everywhere ? [] : Array(selectedProjects),
            studios: everywhere ? [] : Array(selectedStudios)
        )
        Task {
            defer { saving = false }
            do {
                let updated = try await store.saveSecret(request)
                value = ""
                onSaved(updated)
                dismiss()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
