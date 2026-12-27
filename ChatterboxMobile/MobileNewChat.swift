import AVFoundation
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// A widget tap creates a blank ordinary chat, without sending a message or agent turn.
struct MobileWidgetNewChat: View {
    let shortcut: WidgetChatShortcut
    let created: (UUID) -> Void
    @Environment(MobileStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var starting = false
    @State private var attempted = false
    @State private var problem: String?

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                if let problem {
                    MobileProblemCard(problem)
                    Button("Try Again") { Task { await begin() } }
                        .buttonStyle(.borderedProminent).accessibilityIdentifier("widget-chat-retry")
                } else {
                    ProgressView("Opening \(shortcut.title)…")
                }
            }
            .padding(24)
            .navigationTitle("\(shortcut.modelTitle) · Medium")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(starting)
                }
            }
            .interactiveDismissDisabled(starting)
            .task {
                guard !attempted else { return }
                attempted = true
                await begin()
            }
        }
    }

    @MainActor private func begin() async {
        guard !starting else { return }
        starting = true; problem = nil
        do {
            let detail = try await store.newChat(in: nil, backend: shortcut.rawValue,
                settings: .init(model: shortcut.model, effort: shortcut.effort))
            created(detail.summary.id)
            dismiss()
        } catch {
            problem = error.localizedDescription
        }
        starting = false
    }
}

/// Capture the place at the moment the user requests a thread.
struct MobileChatDestination: Identifiable {
    let id = UUID()
    var studio: UUID?
    var hub: UUID?
    var spaceFolder: String?

    // Paths belong to the Mac that supplied them. Only send the destination
    // Mac's own folder after matching the same Hub and portable Space path.
    @MainActor func resolved(on target: MobileStore, from source: MobileStore) async throws -> MobileChatDestination {
        guard source !== target, let hub else { return self }
        let list = try await target.creationHubs()
        let missing = MobileError(message: "That Hub or Space isn’t available on this Mac. Choose another Mac or sync the workspace.")
        guard let other = list.hubs.first(where: { $0.id == hub && !$0.isPlaybookView }) else { throw missing }
        guard let spaceFolder else { return self }
        func portable(_ path: String) -> String {
            let parts = path.split(separator: "/")
            return parts.first == "Users" ? "~/" + parts.dropFirst(2).joined(separator: "/") : path
        }
        let matches = other.spaces.compactMap(\.folder).filter { portable($0) == portable(spaceFolder) }
        guard matches.count == 1 else { throw missing }
        return MobileChatDestination(hub: hub, spaceFolder: matches[0])
    }
}

struct MobileNewChatPrompt: ViewModifier {
    @Binding var destination: MobileChatDestination?
    @Binding var creating: Bool
    let open: (Companion.ChatDetail) -> Void
    @Environment(MobileStore.self) private var store
    @State private var name = ""
    @State private var problem: String?

    private var title: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    func body(content: Content) -> some View {
        content
            .alert("New Chat", isPresented: Binding(
                get: { destination != nil },
                set: { if !$0 { destination = nil } }
            ), presenting: destination) { place in
                TextField("Thread name", text: $name)
                    .accessibilityIdentifier("new-chat-name")
                Button("Cancel", role: .cancel) { clear() }
                let choices = store.hosts?.paired ?? []
                Button(choices.count > 1 ? "Create on " + store.computerFullDisplayName : "Create") {
                    create(in: place, on: store)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(title.isEmpty || creating)
                ForEach(choices.filter { $0 !== store }, id: \.hostID) { target in
                    Button("Create on " + target.computerFullDisplayName) {
                        create(in: place, on: target)
                    }
                    .disabled(title.isEmpty || creating)
                }
            } message: { _ in
                if let problem { Text(problem) }
            }
            .onChange(of: store.dismissSheetsToken) { clear() }
    }

    private func clear() {
        name = ""
        problem = nil
    }

    private func create(in place: MobileChatDestination, on target: MobileStore) {
        let requested = title
        guard !creating, !requested.isEmpty else { return }
        creating = true
        let token = store.dismissSheetsToken
        Task { @MainActor in
            defer { creating = false }
            do {
                // The Mac applies its usual model and effort for this kind of chat.
                let chosen = try await place.resolved(on: target, from: store)
                let detail = try await target.newChat(in: chosen.studio, hub: chosen.hub,
                    spaceFolder: chosen.spaceFolder, backend: nil, title: requested)
                if store.dismissSheetsToken == token {
                    clear()
                    if target === store {
                        store.pendingComposerFocus = detail.summary.id
                        open(detail)
                    } else if let hosts = store.hosts, hosts.active === store, target.isPaired {
                        target.pendingComposerFocus = detail.summary.id
                        target.pendingChat = detail.summary.id
                        hosts.select(target)
                    }
                }
                await target.loadChats(force: true)
                if chosen.hub != nil, target.hosts != nil, target.hosts?.active !== target {
                    await target.loadHubs(force: true)
                }
            } catch {
                guard store.dismissSheetsToken == token else { return }
                name = requested
                problem = error.localizedDescription
                destination = place
            }
        }
    }
}

/// Optional setup from the + context menu, including New Project and Desk tasks.
struct MobileNewChatSheet: View {
    struct Studio: Identifiable, Hashable { var id: UUID; var name: String }
    struct HubOption: Identifiable, Hashable { var id: UUID; var name: String }
    private var studios: [Studio] {
        (store.chatList?.groups ?? []).filter { $0.kind == .studio && $0.hubID == nil }.compactMap { group in
            group.studioID.map { Studio(id: $0, name: group.title) }
        }
    }
    private var hubs: [HubOption] {
        (store.hubList?.hubs ?? []).filter { !$0.isPlaybookView }.map { HubOption(id: $0.id, name: $0.name) }
    }
    let start: (Companion.ChatDetail) -> Void
    @State var studio: UUID?
    @State var hub: UUID? = nil
    @State var spaceFolder: String? = nil
    /// New Project: the chat starts, then becomes the project of the folder chosen here.
    @State private var newProject = false
    @Environment(MobileStore.self) private var source
    @State private var chosenMac: MobileStore?
    @State private var switchingMac = false
    private var store: MobileStore { chosenMac ?? source }
    @Environment(\.dismiss) private var dismiss
    @State private var picks = Companion.SettingsRequest()
    @State private var options: Companion.ChatOptions?
    @State private var problem: String?
    @State private var starting = false
    @State private var message = ""
    @State private var revision = 0
    @State private var loadedRevision: Int?
    @State private var confirmingDiscard = false
    @State private var unpromotedChat: Companion.ChatDetail?
    @State private var showingSettings = false
    /// New Space…, from the Space menu: made in the chosen Hub on the chosen Mac, then picked.
    @State private var addingSpace = false
    @AppStorage(MobileAppearance.keyboardButtonKey, store: AppPreferences.defaults)
    private var keyboardButton: MobileAppearance.KeyboardButtonPosition = .right
    @Environment(\.layoutDirection) private var direction
    @FocusState private var typing: Bool
    /// Its name; empty: named from the first message.
    @State private var name = ""
    /// New Project's folder on the Mac: the folder itself, or the parent of a new subfolder.
    @State private var folder = ""
    @State private var createFolder = true
    @State private var folderName = ""
    @State private var browsing = false
    /// Attachments queued to send with the opening message.
    @State private var pendingImages: [PendingImage] = []
    @State private var attachmentProblem: String?
    @State private var photoPicks: [PhotosPickerItem] = []
    @State private var takingPhoto = false
    @State private var choosingPhotos = false
    @State private var choosingFiles = false
    @State private var preparingVideos = 0
    @State private var sketch: SketchRequest?
    @State private var annotatingPending: PendingImage?

    @ViewBuilder private var hostPicker: some View {
        if let hosts = source.hosts, hosts.paired.count > 1 {
            Menu {
                ForEach(hosts.paired, id: \.hostID) { mac in
                    Button { selectMac(mac) } label: {
                        Label(mac.computerFullDisplayName, systemImage: mac === store ? "checkmark" : "desktopcomputer")
                    }
                }
            } label: {
                HStack {
                    Label("Run on", systemImage: "desktopcomputer").foregroundStyle(.primary)
                    Spacer()
                    if switchingMac { ProgressView() }
                    Text(store.computerFullDisplayName).lineLimit(1)
                    Image(systemName: "chevron.up.chevron.down").font(.caption)
                }
                .font(.subheadline.weight(.medium))
                .padding(.horizontal, 14).frame(minHeight: 44)
                .background(Color.primary.opacity(0.07), in: Capsule())
            }
            .accessibilityIdentifier("new-chat-host")
        }
    }

    private func selectMac(_ mac: MobileStore) {
        guard mac !== store, !starting, !switchingMac else { return }
        let destination = MobileChatDestination(studio: studio, hub: hub, spaceFolder: spaceFolder)
        switchingMac = true
        Task { @MainActor in
            defer { switchingMac = false }
            do {
                let resolved = try await destination.resolved(on: mac, from: store)
                await mac.loadChats(force: true)
                await mac.loadHubs(force: true)
                guard mac.isPaired, mac.problem == nil else {
                    throw MobileError(message: mac.problem ?? "This Mac is unavailable.")
                }
                chosenMac = mac
                spaceFolder = resolved.spaceFolder
                folder = ""
                picks = Companion.SettingsRequest()
                options = nil
                revision += 1
            } catch { problem = error.localizedDescription }
        }
    }

    private func openCreated(_ chat: Companion.ChatDetail) {
        dismiss()
        if store === source { start(chat) }
        else if let hosts = source.hosts, hosts.active === source && store.isPaired {
            store.pendingChat = chat.summary.id
            hosts.select(store)
        }
    }

    private var destination: String {
        if newProject { return "New Project" }
        if let hub { return hubs.first { $0.id == hub }?.name ?? "Hub" }
        if let studio { return studios.first { $0.id == studio }?.name ?? "Studio" }
        return "Chats"
    }

    private func move(toHub id: UUID? = nil, studioID: UUID? = nil, project: Bool = false) {
        if studio != studioID { revision += 1 }
        if hub != id { spaceFolder = nil }
        hub = id
        studio = studioID
        newProject = project
        if project { typing = false }
    }

    private func spacePicker(in hubID: UUID) -> some View {
        let spaces = store.hubList?.hubs.first { $0.id == hubID }?.spaces.filter {
            $0.folder?.isEmpty == false
        } ?? []
        let current = spaces.first { $0.folder == spaceFolder }?.name ?? "Hub only"
        // A menu, not a bare Picker, so it can offer New Space… under the choices.
        return Menu {
            Picker("Space", selection: $spaceFolder) {
                Text("Hub only").tag(nil as String?)
                ForEach(spaces) { space in
                    Text(space.name).tag(space.folder)
                }
            }
            .pickerStyle(.inline)
            Divider()
            Button { addingSpace = true } label: {
                Label("New Space\u{2026}", systemImage: "folder.badge.plus")
            }
            .accessibilityIdentifier("new-chat-new-space")
        } label: {
            HStack(spacing: 4) {
                Text(current).lineLimit(1)
                Image(systemName: "chevron.up.chevron.down").font(.caption)
            }
        }
        .accessibilityLabel("Space, \(current)")
        .accessibilityValue(current)
        .accessibilityIdentifier("new-chat-space")
        .onChange(of: spaces.map(\.folder)) { _, folders in
            if !folders.contains(spaceFolder) { spaceFolder = nil }
        }
    }

    private var projectFolderName: String {
        let typed = folderName.trimmingCharacters(in: .whitespacesAndNewlines)
        return typed.isEmpty ? name.trimmingCharacters(in: .whitespacesAndNewlines) : typed
    }
    private var projectReady: Bool {
        !newProject || (!folder.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && (!createFolder || !projectFolderName.isEmpty))
    }

    private var preparingMedia: Bool { preparingVideos > 0 || !photoPicks.isEmpty }

    private var uploadUsage: PromptUpload {
        PromptUpload(bytes: pendingImages.reduce(0) { $0 + $1.upload.data.count })
    }

    private var hasMessage: Bool {
        !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var hasContent: Bool {
        hasMessage || !pendingImages.isEmpty
    }

    private var hasDraft: Bool {
        hasContent || !name.isEmpty || !folderName.isEmpty
    }

    private var ready: Bool {
        loadedRevision == revision && options != nil && !starting && !switchingMac && projectReady && !preparingMedia && !uploadUsage.isOver
    }

    private var accent: Color {
        options.map { mobileProviderColor(CompactModelPicker.provider($0)) } ?? .secondary
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    hostPicker
                    HStack(spacing: 10) {
                        destinationMenu
                        Spacer(minLength: 0)
                    }
                    if let hub {
                        HStack {
                            Label("Space", systemImage: "folder")
                            Spacer(minLength: 8)
                            spacePicker(in: hub).labelsHidden().tint(.accentColor)
                        }
                        .font(.subheadline.weight(.medium))
                        .padding(.horizontal, 14).frame(minHeight: 44)
                        .background(Color.primary.opacity(0.07), in: Capsule())
                    }
                    if newProject { projectOptions }
                    composer
                    if let problem {
                        HStack {
                            Text(problem).font(.footnote).foregroundStyle(.orange)
                            if loadedRevision != revision {
                                Button("Retry") { revision += 1 }.font(.subheadline.bold())
                            }
                        }
                    }
                    if let options {
                        CompactModelPicker(options: options, browsing: .constant(nil),
                                           apply: choose, quickSwitchOnly: true)
                            .id(showingSettings)
                    }
                    if !newProject { nameField }
                }
                .buttonStyle(.plain)
                .frame(maxWidth: 550)
                .padding(.horizontal, 16).padding(.vertical, 12)
                .frame(maxWidth: .infinity)
                .disabled(starting || switchingMac)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle(newProject ? "New Project" : "New Chat")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        if hasDraft { confirmingDiscard = true } else { dismiss() }
                    } label: { Image(systemName: "xmark") }
                    .accessibilityLabel("Cancel").disabled(starting)
                    .confirmationDialog("Discard this draft?", isPresented: $confirmingDiscard, titleVisibility: .visible) {
                        Button("Discard draft", role: .destructive) { dismiss() }
                        Button("Keep editing", role: .cancel) {}
                    }
                }
                if typing && keyboardButton != .none {
                    ToolbarItem(placement: keyboardButton.isLeading(in: direction) ? .topBarLeading : .confirmationAction) {
                        Button { typing = false } label: { Image(systemName: "keyboard.chevron.compact.down") }
                            .accessibilityLabel("Hide keyboard")
                    }
                }
            }
            .task(id: revision) { await load() }
            .sheet(isPresented: $browsing) {
                MacProjectFolderPicker(initialPath: folder.isEmpty ? nil : folder) { folder = $0 }
            }
            .sheet(isPresented: $showingSettings) {
                if let options {
                    ChatSettingsSheet(options: options, apply: choose)
                }
            }
            .sheet(isPresented: $addingSpace) {
                if let hub {
                    MobileNewSpaceSheet(hubID: hub, hubName: hubs.first { $0.id == hub }?.name ?? "this Hub") { space in
                        spaceFolder = space.folder
                    }
                    .environment(store)
                }
            }
            .fullScreenCover(item: $sketch) { request in
                SketchView(request: request) { image, notes in
                    if let data = image.pngData() {
                        addImage(data, name: "Sketch")
                    }
                    if !notes.isEmpty {
                        message = SendDelayPreference.combine(message, with: notes)
                    }
                }
            }
            .fullScreenCover(item: $annotatingPending) { pending in
                let fullImage = UIImage(data: pending.upload.data) ?? pending.preview
                MobileReviewView(
                    source: .image(fullImage, name: pending.upload.name),
                    extras: MobileReviewExtras(image: fullImage),
                    submitTitle: "Add",
                    originalAttached: true
                ) { result in
                    if !result.images.isEmpty { pendingImages.append(contentsOf: result.images) }
                    if !result.text.isEmpty { message = SendDelayPreference.combine(message, with: result.text) }
                }
            }
            .fullScreenCover(isPresented: $takingPhoto) {
                MobileCameraPicker { data, name in
                    addImage(data, name: name)
                }
                .ignoresSafeArea()
            }
            .photosPicker(isPresented: $choosingPhotos, selection: $photoPicks, maxSelectionCount: 6, matching: .any(of: [.images, .videos]), preferredItemEncoding: .current)
            .onChange(of: photoPicks) { _, picks in
                guard !picks.isEmpty else { return }
                Task { await addPhotos(picks) }
            }
            .fileImporter(isPresented: $choosingFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
                guard case .success(let urls) = result else { return }
                addFiles(urls)
            }
            .dropDestination(for: Data.self) { items, _ in
                let before = pendingImages.count
                for data in items { addImage(data, name: "Image") }
                return pendingImages.count > before
            }
        }
        .environment(store)
        .interactiveDismissDisabled(hasDraft || starting)
        .alert("Couldn’t set up the project", isPresented: Binding(
            get: { unpromotedChat != nil },
            set: { if !$0 { unpromotedChat = nil } }
        ), presenting: unpromotedChat) { chat in
            Button("Open Chat") { openCreated(chat) }
        } message: { _ in
            Text([problem, hasContent ? "Your message is saved as an unsent draft." : nil,
                  "The chat is in Chats. Use Make Project in its menu to try again."].compactMap { $0 }.joined(separator: " "))
        }
    }

    private var destinationMenu: some View {
        Menu {
            Button { move() } label: { Label("Chats", systemImage: "bubble.left.and.bubble.right") }
            if !hubs.isEmpty {
                Section("Hubs") {
                    ForEach(hubs) { item in
                        Button(item.name) { move(toHub: item.id) }
                    }
                }
            }
            if !studios.isEmpty {
                Section("Studios") {
                    ForEach(studios) { item in Button(item.name) { move(studioID: item.id) } }
                }
            }
            Section {
                Button { move(project: true) } label: { Label("New Project…", systemImage: "folder.badge.plus") }
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: newProject ? "folder" : hub != nil ? "atom" : studio != nil ? "paintpalette" : "bubble.left.and.bubble.right")
                Text(destination).lineLimit(1).truncationMode(.middle)
                Image(systemName: "chevron.down").font(.caption2.bold()).foregroundStyle(.secondary)
            }
            .font(.subheadline.weight(.medium))
            .padding(.horizontal, 14).frame(minHeight: 42)
            .background(Color.primary.opacity(0.07), in: Capsule())
        }
        .accessibilityLabel("Start in \(destination)")
        .accessibilityIdentifier("new-chat-place")
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let attachmentProblem {
                HStack {
                    Label(attachmentProblem, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
                    Spacer(minLength: 0)
                    Button("Dismiss", systemImage: "xmark.circle.fill") { self.attachmentProblem = nil }
                        .labelStyle(.iconOnly).foregroundStyle(.secondary)
                }
            }
            if !pendingImages.isEmpty || preparingMedia { pendingTray }
            if !pendingImages.isEmpty {
                PromptUploadMeter(usage: uploadUsage, accent: accent, includesDelayed: false)
            }
            TextField("What would you like to do?", text: $message, axis: .vertical)
                .font(.body).lineLimit(3...7).focused($typing)
                .accessibilityIdentifier("new-chat-message")
            Divider()
            HStack(spacing: 8) {
                Menu {
                    Button { openCamera() } label: { Label("Take Photo", systemImage: "camera") }
                    Button { typing = false; choosingPhotos = true } label: { Label("Photos & Videos", systemImage: "photo.on.rectangle") }
                    Button { typing = false; choosingFiles = true } label: { Label("Files", systemImage: "folder") }
                    Button { pasteFromClipboard() } label: { Label("Paste", systemImage: "doc.on.clipboard") }
                    Button { typing = false; sketch = SketchRequest(background: nil) } label: { Label("Sketch", systemImage: "pencil.tip.crop.circle") }
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 34, height: 34)
                        .background(Circle().fill(Color.primary.opacity(0.11)))
                        .frame(width: 40, height: 40)
                        .contentShape(Circle())
                }
                .accessibilityLabel("Add a photo, video, file, or sketch")
                .accessibilityIdentifier("new-chat-attach")

                if let options {
                    modelButton(options)
                } else {
                    ProgressView().controlSize(.small)
                    Text("Loading models…").font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Button { begin() } label: {
                    Group {
                        if starting {
                            ProgressView().controlSize(.small).tint(.white)
                        } else {
                            Image(systemName: "arrow.up")
                                .font(.system(size: 16, weight: .bold))
                                .foregroundStyle(.white)
                        }
                    }
                    .frame(width: 36, height: 36)
                    .background(Circle().fill(accent))
                    .frame(width: 44, height: 44)
                    .contentShape(Circle())
                    .opacity(ready ? 1 : 0.35)
                }
                .disabled(!ready)
                .accessibilityLabel(hasContent ? "Send" : "Start")
                .accessibilityIdentifier("new-chat-start")
            }
        }
        .padding(16)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 22))
        .overlay(RoundedRectangle(cornerRadius: 22).strokeBorder(accent.opacity(typing ? 0.85 : 0.42), lineWidth: 1.25))
    }

    private var pendingTray: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(pendingImages) { pending in
                    HStack(spacing: 6) {
                        if pending.isVideo {
                            HStack(spacing: 6) {
                                Image(uiImage: pending.preview)
                                    .resizable().aspectRatio(contentMode: .fill)
                                    .frame(width: 28, height: 28)
                                    .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                                    .overlay {
                                        Image(systemName: "play.fill")
                                            .font(.system(size: 10, weight: .bold))
                                            .foregroundStyle(.white)
                                            .shadow(radius: 1.5)
                                    }
                                Text(pending.durationText.map { "\(pending.upload.name) \u{00B7} \($0)" } ?? pending.upload.name)
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .frame(maxWidth: 160, alignment: .leading)
                            }
                        } else if pending.isFile {
                            PendingFileLabel(pending: pending)
                        } else {
                            Button { typing = false; annotatingPending = pending } label: {
                                HStack(spacing: 6) {
                                    Image(uiImage: pending.preview)
                                        .resizable().aspectRatio(contentMode: .fill)
                                        .frame(width: 28, height: 28)
                                        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                                    Text(pending.upload.name)
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                        .frame(maxWidth: 160, alignment: .leading)
                                    Image(systemName: "pencil")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Annotate \(pending.upload.name)")
                        }
                        Button { pendingImages.removeAll { $0.id == pending.id } } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .frame(minWidth: 24, minHeight: 28)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Remove \(pending.upload.name)")
                    }
                    .font(.callout)
                    .padding(.leading, 4)
                    .padding(.trailing, 6)
                    .padding(.vertical, 4)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color(uiColor: .secondarySystemFill)))
                }
                if preparingMedia {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("Preparing files\u{2026}").font(.callout).foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color(uiColor: .secondarySystemFill)))
                }
            }
            .padding(.vertical, 2)
        }
        .accessibilityIdentifier("new-chat-attachment-tray")
    }

    private func modelButton(_ options: Companion.ChatOptions) -> some View {
        let provider = CompactModelPicker.provider(options)
        let icon = Backend(rawValue: provider).map { Image($0.iconName) }
            ?? Image(systemName: provider == "open" ? "desktopcomputer" : "cloud.fill")
        let modelTitle = ChatSettingsLabels.modelName(options) ?? options.model
        let effortTitle = ChatSettingsLabels.effortLabel(options)
        let card = RoundedRectangle(cornerRadius: 12, style: .continuous)
        return Button {
            typing = false
            showingSettings = true
        } label: {
            HStack(spacing: 8) {
                icon.resizable().scaledToFit().frame(width: 16, height: 16)
                    .foregroundStyle(accent)
                    .frame(width: 30, height: 30)
                    .background(accent.opacity(0.1), in: Circle())
                    .overlay(Circle().strokeBorder(accent, lineWidth: 1))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text(modelTitle).font(.caption.weight(.semibold))
                        .lineLimit(1).minimumScaleFactor(0.85)
                    if effortTitle != nil || options.fastMode == true {
                        HStack(spacing: 4) {
                            if options.fastMode == true { Image(systemName: "bolt.fill") }
                            if let effortTitle { Text(effortTitle).lineLimit(1).minimumScaleFactor(0.85) }
                        }
                        .font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.leading, 7).padding(.trailing, 12).padding(.vertical, 6)
            .frame(minHeight: 44)
            .background(Color.primary.opacity(0.055), in: card)
            .overlay(card.strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.8))
            .contentShape(card)
        }
        .accessibilityHint("Change model, effort and permissions")
        .accessibilityIdentifier("new-chat-model")
    }

    private var nameField: some View {
        HStack {
            Image(systemName: "textformat").foregroundStyle(.secondary)
            TextField(newProject ? "Project name" : "Name this chat (optional)", text: $name)
                .accessibilityIdentifier("new-chat-name")
        }
        .font(.subheadline).padding(14)
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 14))
    }

    private var projectOptions: some View {
        VStack(alignment: .leading, spacing: 12) {
            nameField
            Button { browsing = true } label: {
                HStack {
                    Label(folder.isEmpty ? "Choose a Mac Folder" : folder, systemImage: "folder")
                        .lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Image(systemName: "chevron.right").font(.caption)
                }.frame(minHeight: 40).contentShape(Rectangle())
            }
            .accessibilityIdentifier("new-project-browse")
            .accessibilityValue(folder)
            Toggle("Create a new subfolder", isOn: $createFolder)
                .accessibilityIdentifier("new-project-create-folder")
            if createFolder {
                TextField(name.isEmpty ? "Folder name" : name, text: $folderName)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .accessibilityIdentifier("new-project-folder-name")
                    .padding(12).background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
            }
        }
        .font(.subheadline)
    }


    private func choose(_ change: Companion.SettingsRequest) {
        picks.add(change, backend: options?.backend)
        revision += 1
    }

    private func load() async {
        let request = revision
        problem = nil
        do {
            let fresh = try await store.newChatOptions(picks, studio: studio)
            guard !Task.isCancelled, request == revision else { return }
            options = fresh
            loadedRevision = request
        } catch {
            guard !Task.isCancelled, request == revision else { return }
            problem = error.localizedDescription
        }
    }

    private func begin() {
        guard ready, let options else { return }
        typing = false
        starting = true
        Task {
            do {
                // The settings as shown, so the chat starts exactly as picked.
                let settings = Companion.SettingsRequest(model: options.model, effort: options.effort, mode: options.mode, fastMode: options.fastMode,
                                                         openModel: options.openModel, bedrockModel: options.bedrockModel)
                var detail = try await store.newChat(in: newProject ? nil : studio,
                                                      hub: newProject ? nil : hub,
                                                      spaceFolder: newProject ? nil : spaceFolder,
                                                      backend: options.backend, preset: picks.preset,
                                                      settings: settings, title: name)
                if newProject {
                    // The fresh chat becomes the folder's project chat, before its first message.
                    do {
                        detail = try await store.promote(detail.summary.id, using: .init(kind: .project,
                            folder: folder.trimmingCharacters(in: .whitespacesAndNewlines),
                            newFolderName: createFolder ? projectFolderName : nil))
                    } catch {
                        // Creation succeeded. Don't offer another Send into a different chat.
                        if hasContent {
                            let draft = store.composer(for: detail.summary.id)
                            // Attachments first: a draft emptied of text with nothing attached is let go.
                            draft.images = pendingImages
                            draft.text = message
                        }
                        problem = error.localizedDescription
                        unpromotedChat = detail
                        await store.loadChats(force: true)
                        return
                    }
                }
                if hasContent {
                    let draft = store.composer(for: detail.summary.id)
                    // Attachments first: a draft emptied of text with nothing attached is let go.
                    draft.images = pendingImages
                    draft.text = message
                    draft.sendPending = true
                }
                openCreated(detail)
                await store.loadChats(force: true)
                if store.hosts != nil, store.hosts?.active !== store {
                    await store.loadHubs(force: true)
                }
            } catch {
                problem = error.localizedDescription
                starting = false
            }
        }
    }

    private func openCamera() {
        typing = false
        guard MobileCameraPicker.isAvailable else {
            attachmentProblem = "Camera isn't available on this device."
            return
        }
        takingPhoto = true
    }

    private func pasteFromClipboard() {
        let result = store.readClipboard(imagesOnly: false)
        if !result.images.isEmpty {
            pendingImages.append(contentsOf: result.images)
        }
        if !result.texts.isEmpty {
            let joined = result.texts.joined(separator: "\n")
            let existing = message.trimmingCharacters(in: .whitespacesAndNewlines)
            message = existing.isEmpty ? joined : message + "\n\n" + joined
        }
        if let problem = result.problem {
            attachmentProblem = problem
        } else if result.images.isEmpty && result.texts.isEmpty {
            attachmentProblem = "Nothing to paste from the clipboard."
        }
    }

    private func addPhotos(_ picks: [PhotosPickerItem]) async {
        for pick in picks {
            let isVideo = pick.supportedContentTypes.contains { $0.conforms(to: .movie) || $0.conforms(to: .video) }
            if isVideo {
                if let movie = try? await pick.loadTransferable(type: PickedMovie.self) {
                    let ext = movie.url.pathExtension.isEmpty ? "mov" : movie.url.pathExtension
                    await addVideo(at: movie.url, name: "Video.\(ext)")
                } else {
                    attachmentProblem = "Couldn't load that video from Photos."
                }
            } else if let data = try? await pick.loadTransferable(type: Data.self) {
                addImage(data, name: "Photo")
            } else {
                attachmentProblem = "Couldn't load that photo."
            }
        }
        photoPicks = []
    }

    /// Anything picked in the Files app. Access to the files is asked for right away, while the
    /// picker's grant is fresh, and given back once they're read.
    private func addFiles(_ urls: [URL]) {
        let picked = urls.map { (url: $0, scoped: $0.startAccessingSecurityScopedResource()) }
        preparingVideos += 1
        Task {
            defer { preparingVideos -= 1 }
            for (url, scoped) in picked {
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                let name = url.lastPathComponent
                do {
                    if PendingImage.isVideo(name) {
                        if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, exceedsFileLimit(size, name: name) { continue }
                        let ext = url.pathExtension.lowercased()
                        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("file-\(UUID().uuidString).\(ext.isEmpty ? "mp4" : ext)")
                        guard (try? FileManager.default.copyItem(at: url, to: temp)) != nil else {
                            throw MobileError(message: "Couldn't read \(name).")
                        }
                        await addVideo(at: temp, name: name)
                    } else {
                        let file = try await PendingImage.load(url)
                        guard !exceedsFileLimit(file.upload.data.count, name: file.upload.name) else { continue }
                        pendingImages.append(file)
                    }
                } catch { attachmentProblem = error.localizedDescription }
            }
        }
    }

    private func addVideo(at url: URL, name: String) async {
        preparingVideos += 1
        defer {
            preparingVideos -= 1
            try? FileManager.default.removeItem(at: url)
        }
        if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
           exceedsFileLimit(size, name: name) { return }
        let asset = AVURLAsset(url: url)
        let duration = (try? await asset.load(.duration)).map(CMTimeGetSeconds) ?? 0
        let durationText: String? = duration.isFinite && duration > 0
            ? String(format: "%d:%02d", Int(duration) / 60, Int(duration.rounded()) % 60)
            : nil
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 512, height: 512)
        let thumb: UIImage
        if let cg = try? await generator.image(at: .zero).image {
            thumb = UIImage(cgImage: cg)
        } else {
            thumb = UIGraphicsImageRenderer(size: CGSize(width: 128, height: 128)).image { ctx in
                UIColor.secondarySystemFill.setFill()
                ctx.fill(CGRect(x: 0, y: 0, width: 128, height: 128))
            }
        }
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe), !data.isEmpty else {
            attachmentProblem = "Couldn't read \(name)."
            return
        }
        guard !exceedsFileLimit(data.count, name: name) else { return }
        pendingImages.append(PendingImage(preview: thumb, upload: .init(name: name, data: data), isVideo: true, durationText: durationText))
    }

    private func exceedsFileLimit(_ size: Int, name: String) -> Bool {
        let usage = PromptUpload(bytes: size)
        guard usage.isOver else { return false }
        attachmentProblem = "\(name) is too large (\(usage.label)). Choose a smaller file."
        return true
    }

    private func addImage(_ data: Data, name: String) {
        guard !exceedsFileLimit(data.count, name: name) else { return }
        guard let pending = PendingImage.make(from: data, name: name) else {
            attachmentProblem = "Couldn't read \(name)."
            return
        }
        pendingImages.append(pending)
    }
}
