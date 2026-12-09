import AVFoundation
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// An image or video waiting to go with the next message.
struct PendingImage: Identifiable {
    let id = UUID()
    var preview: UIImage
    var upload: Companion.Upload
    var isVideo = false
    var durationText: String? = nil
}

private struct PickedMovie: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { movie in
            SentTransferredFile(movie.url)
        } importing: { received in
            let ext = received.file.pathExtension.isEmpty ? "mov" : received.file.pathExtension
            let dest = FileManager.default.temporaryDirectory.appendingPathComponent("picked-\(UUID().uuidString).\(ext)")
            try FileManager.default.copyItem(at: received.file, to: dest)
            return PickedMovie(url: dest)
        }
    }
}

/// Invalidates queued scroll work when the reader drags or a newer follow request replaces it.
/// Reference-typed so every drag update doesn't redraw the chat.
final class ScrollWork {
    var generation = 0
    var request = 0
    var dragging = false
    var towardNewest = false
}

/// Tracks scroll position and each reply start's vertical offset so tapping ↑ jumps to the top
/// of the reply currently being read, then steps back turn by turn. Reference-typed so scrolling
/// never triggers SwiftUI view redraws.
final class ReplyScrollTracker {
    var viewportTopY: CGFloat = 0
    var hasViewport = false
    var rowY: [UUID: CGFloat] = [:]
    private var lastJumpTarget: UUID?
    private var lastJumpAt: Date = .distantPast

    func clearPendingJump() {
        lastJumpTarget = nil
    }

    func prune(keeping ids: Set<UUID>) {
        if rowY.count > ids.count {
            rowY = rowY.filter { ids.contains($0.key) }
        }
    }

    func nextTarget(in starts: [UUID], firstItem: UUID?, now: Date = .now) -> UUID? {
        guard !starts.isEmpty else { return nil }
        let tolerance: CGFloat = 24

        let target: UUID?
        if hasViewport, !rowY.isEmpty {
            // Newest reply whose start sits above the top edge of the visible transcript.
            let measured = starts.last { id in
                guard let y = rowY[id] else { return false }
                return y < viewportTopY - tolerance
            }
            // Rapid repeated taps while a 0.3s scroll animation is still in flight: step one turn
            // earlier rather than re-targeting the same reply.
            if let last = lastJumpTarget,
               now.timeIntervalSince(lastJumpAt) < 0.6,
               let lastIdx = starts.lastIndex(of: last) {
                let measuredIdx = measured.flatMap { starts.lastIndex(of: $0) }
                if measuredIdx == nil || measuredIdx! >= lastIdx {
                    target = lastIdx > 0 ? starts[lastIdx - 1] : (firstItem ?? starts.first)
                } else {
                    target = measured
                }
            } else if let measured {
                target = measured
            } else {
                // Already at or above the first reply start: jump to the very top of the transcript.
                target = firstItem ?? starts.first
            }
        } else {
            // Fallback before geometry settles or on iOS < 18: walk backwards from the newest reply.
            if let last = lastJumpTarget, let idx = starts.lastIndex(of: last) {
                target = idx > 0 ? starts[idx - 1] : (firstItem ?? starts.first)
            } else {
                target = starts.last
            }
        }

        if let target {
            lastJumpTarget = target
            lastJumpAt = now
        }
        return target
    }
}

/// Reports whether the visible part of a scroll view is within a couple of lines of its end,
/// measured from the scroll geometry (iOS 18 and later).
private struct NearBottom: ViewModifier {
    var report: (Bool) -> Void
    var settled: (Bool) -> Void
    var onViewportTop: (CGFloat) -> Void = { _ in }
    var onScrollActivity: (Bool) -> Void = { _ in }
    @available(iOS 18, *)
    private func nearBottom(_ geometry: ScrollGeometry) -> Bool {
        geometry.contentSize.height - geometry.visibleRect.maxY < 40
    }
    @available(iOS 18, *)
    private func viewportTop(_ geometry: ScrollGeometry) -> CGFloat {
        (geometry.contentOffset.y + geometry.contentInsets.top).rounded()
    }
    func body(content: Content) -> some View {
        if #available(iOS 18, *) {
            content.onScrollGeometryChange(for: Bool.self) { nearBottom($0) } action: { _, near in
                report(near)
            }
            .onScrollGeometryChange(for: CGFloat.self) { viewportTop($0) } action: { _, topY in
                onViewportTop(topY)
            }
            .onScrollPhaseChange { _, phase, context in
                switch phase {
                case .tracking, .interacting, .decelerating:
                    onScrollActivity(true)
                case .idle:
                    onViewportTop(viewportTop(context.geometry))
                    settled(nearBottom(context.geometry))
                    onScrollActivity(false)
                case .animating:
                    break
                }
            }
        } else {
            content
        }
    }
}

/// Bottom alignment is useful on opening and for short chats. Applying it to every size change
/// also shifts a reader upward when a new row is appended below them; following is explicit.
private struct TranscriptAnchors: ViewModifier {
    var following: Bool
    func body(content: Content) -> some View {
        if #available(iOS 18, *) {
            content.defaultScrollAnchor(.bottom)
                .defaultScrollAnchor(.top, for: .sizeChanges)
        } else {
            content.defaultScrollAnchor(following ? .bottom : .top)
        }
    }
}

private struct SeenSyncModifier: ViewModifier {
    let revision: Int?
    let isRunning: Bool
    let scenePhase: ScenePhase
    let onAppearExtra: () -> Void
    let onSeen: () -> Void

    func body(content: Content) -> some View {
        content
            .onAppear { onSeen(); onAppearExtra() }
            .onDisappear { onSeen() }
            .onChange(of: revision) { _, _ in
                if scenePhase == .active, !isRunning { onSeen() }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { onSeen() }
            }
    }
}

/// One chat: its transcript, kept current while it's open, and a message box.
struct ChatDetailView: View {
    let chat: Companion.ChatSummary
    /// Opens another chat (a fork) in this one's place.
    var open: (Companion.ChatSummary) -> Void = { _ in }
    let history: MobileChatHistory
    /// Archiving closes the chat: the list stays as it was, with nothing open beside it.
    var closeChat: () -> Void = {}
    @Environment(MobileStore.self) private var store
    /// Next Steps suggestions you closed on this device, until new ones arrive.
    @State private var dismissedSteps: [String]?
    /// The Next Steps set you opened; a new set arrives folded to one line.
    @State private var expandedSteps: [String]?
    @State private var confirmingRestart = false
    /// The chat's width, so the narrow bar's title row can span it (a principal toolbar item
    /// only takes the width it's given).
    @State private var barWidth: CGFloat = 0
    /// A closed Duo: iOS runs Back, ⋯ and Feedback down a rail beside the window, so the bar
    /// holds only the title row and the sidebar button.
    @State private var hasSideRail = false
    @State private var promoting: ChatPromotionTarget?
    @State private var controllingSession = false
    @State private var sessionControlStatus: String?
    private var detail: Companion.ChatDetail? { history.detail }
    private var composerState: MobileComposerDraft<PendingImage> { store.composer(for: chat.id) }
    private var draft: String {
        get { composerState.text }
        nonmutating set { composerState.text = newValue }
    }
    private var pendingImages: [PendingImage] {
        get { composerState.images }
        nonmutating set { composerState.images = newValue }
    }
    private var sending: Bool { composerState.sending }
    /// Visibility and intent are separate: the keyboard or a taller composer can temporarily
    /// cover the end without the reader choosing to stop following it.
    @State private var atBottom = true
    @State private var followingNewest = true
    /// Counts the reader's drags: scroll work queued before one is dropped.
    @State private var scrollWork = ScrollWork()
    @State private var replyScroll = ReplyScrollTracker()
    @State private var showReplyScrollButton = false
    @State private var replyScrollHideTask: Task<Void, Never>?
    private static let transcriptSpace = "chatTranscriptContent"
    @State private var pinRequests = 0
    @State private var layoutRequests = 0
    /// Whether the transcript has been scrolled to the end since it opened with messages in it.
    /// On a slow connection the messages come long after the view does.
    @State private var pinnedLoaded = false
    /// A cover or navigation transition can make this same transcript appear again.
    /// Only a genuinely new view gets the unconditional opening scroll.
    @State private var opened = false
    @Environment(\.scenePhase) private var scenePhase
    @State private var error: String?
    @State private var retryingRateLimit = false
    @FocusState private var composing: Bool
    @State private var keyboardVisible = false
    private var keyboardShown: Bool { composing || keyboardVisible }
    /// The sketch canvas, when open.
    @State private var sketch: SketchRequest?
    /// A pending image in the composer, tapped to add notes before sending.
    @State private var annotatingPending: PendingImage?
    @State private var preparingVideo = false
    @State private var photoPicks: [PhotosPickerItem] = []
    @State private var choosingPhotos = false
    @State private var choosingFiles = false
    @State private var reviewingPDF: Companion.File?
    /// Web link tapped in the transcript: lets you open in Agent Browser or Safari.
    @State private var pendingWebLink: URL?
    /// Shown when submitting a new prompt while a queue already exists, letting the user choose Do Now vs Add to Queue.
    @State private var confirmingQueueChoice = false
    @State private var showingSettings = false
    @State private var renaming = false
    @State private var newTitle = ""
    /// The Brief editor, and its text while editing.
    @State private var editingBrief = false
    @State private var briefText = ""
    @State private var askingSidequest = false
    @State private var sidequestTask = ""
    /// Start a Work Thread's sheet (plans/work-threads.md), and Link to a Task's list.
    @State private var startingWork = false
    @State private var linkingTask = false
    /// About this thread, dropped down from the title (MobileAboutPanel.swift). On a wide layout
    /// the list gives it a column instead, and this chat follows the column's requests.
    @State private var showingAbout = false
    @Environment(MobileAboutColumn.self) private var aboutColumn: MobileAboutColumn?
    @Environment(\.railTab) private var railTab
    @AppStorage(MobileAppearance.queuedKey, store: AppPreferences.defaults) private var queuedColorID = ReaderStyle.queuedDefault
    /// A message About asked to see (a file or draft in it).
    @State private var revealRequest: UUID?
    @State private var chatHeight: CGFloat = 0
    @State private var questionContentHeight: CGFloat = 0

    private var pendingQuestion: Companion.Item? {
        detail?.items.first { $0.kind == .questions && $0.isPending && !($0.questions ?? []).isEmpty }
    }

    private var queuedItems: [Companion.Item] {
        (detail?.items ?? []).filter { $0.kind == .user && $0.isQueued == true }
    }

    private var summary: Companion.ChatSummary { detail?.summary ?? chat }
    #if DEBUG
    private static let settingsDetents: Set<PresentationDetent> =
        ProcessInfo.processInfo.environment["CHATTERBOX_TEST_SETTINGS"] == "large" ? [.large] : [.medium, .large]
    #else
    private static let settingsDetents: Set<PresentationDetent> = [.medium, .large]
    #endif
    private var isBedrock: Bool { (detail?.options?.bedrockModel ?? summary.bedrockModel) != nil }
    private var colorBackend: String { isBedrock ? "bedrock" : summary.backend }
    private var agentAccent: Color { MobileConversationStyle.accent(for: colorBackend) }

    private var chatNavigationTitle: String { summary.project ?? summary.title }

    private var chatBody: some View {
        transcript
        .background {
            GeometryReader { geo in
                Color.clear
                    .onAppear { chatHeight = geo.size.height }
                    .onChange(of: geo.size.height) { _, h in chatHeight = h }
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            VStack(spacing: 0) {
                MobileSidequestStrip(summary: summary, chats: store.chatList?.groups.flatMap(\.chats) ?? [], open: open) {
                    let parent = summary.sidequestOf.flatMap { id in store.chatList?.groups.flatMap(\.chats).first { $0.id == id } }
                    perform { try await store.setArchived(true, chat: chat.id) }
                    if let parent { open(parent) }
                }
                // A work thread: whom it works for; a front thread: one-tap pills for its open work threads.
                let allChats = store.chatList?.groups.flatMap(\.chats) ?? []
                MobileWorkHeader(summary: summary, detail: detail, chats: allChats, open: open)
                MobileFrontWorkStrip(summary: summary, detail: detail, chats: allChats, open: open)
            }
        }
        // Opening/viewing/leaving a chat clears it from New replies on both phone and Mac.
        .modifier(SeenSyncModifier(revision: detail?.revision, isRunning: summary.isRunning,
                                   scenePhase: scenePhase, onAppearExtra: sendIfPending, onSeen: markChatSeen))
        // The open Duo: this session's buttons in the rail (MobileRail.swift).
        .modifier(RailHooks(chat: chat.id, tab: railTab, wide: aboutColumn != nil, register: registerRail))
        // Swipe in from the right edge for the session's sidebar (About; Shelby, 2026-11-20).
        .modifier(RightEdgeOpens(enabled: !aboutShown) { toggleAbout() })
        // A review's Send filled the box: send it now, as the send button would.
        .onChange(of: store.offlineFlushed?.seq) { _, _ in
            guard let flushed = store.offlineFlushed, flushed.chatID == chat.id else { return }
            history.apply(flushed.detail)
            error = nil
        }
        .onChange(of: composerState.sendPending) { _, pending in if pending { sendIfPending() } }
        // The Desk says which task this session carries (its menu's task items).
        .task(id: chat.id) { _ = try? await store.desk() }
        .safeAreaInset(edge: .bottom) { composer }
        .overlay {
            if showingAbout, aboutColumn == nil {
                MobileAboutDropDown(isPresented: $showingAbout) { aboutPanel }
            }
        }
        .onChange(of: aboutColumn?.request?.number) {
            if let action = aboutColumn?.request?.action { handleAbout(action) }
        }
        .environment(\.openAgentBrowser) { store.openAgentBrowser(for: chat.id) }
        .environment(\.openURL, OpenURLAction { url in
            let scheme = url.scheme?.lowercased() ?? ""
            if (scheme == "chatterbox" || scheme == Flavor.current.urlScheme),
               url.host?.lowercased() == "browser" {
                let target = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                    .queryItems?.first(where: { $0.name == "url" })?.value
                store.openAgentBrowser(for: chat.id, url: target)
                return .handled
            }
            if scheme == "chatterbox-document" {
                if let id = url.host.flatMap(UUID.init(uuidString:)),
                   let file = detail?.items.flatMap(\.attachments).first(where: { $0.id == id }) {
                    reviewingPDF = file
                } else { error = "That PDF is no longer listed in this chat. Refresh the chat and try again." }
                return .handled
            }
            if scheme == "file" || scheme == "chatterbox-path" {
                let target = scheme == "file" ? url.absoluteString : URL(fileURLWithPath: url.path).absoluteString
                store.openAgentBrowser(for: chat.id, url: target)
                return .handled
            }
            if scheme == "http" || scheme == "https" {
                pendingWebLink = url
                return .handled
            }
            return .systemAction(url)
        })
        .confirmationDialog(
            pendingWebLink.map { link in link.host.map { host in "\(host)\(link.path == "/" ? "" : link.path)" } ?? link.absoluteString } ?? "Open Link",
            isPresented: Binding(get: { pendingWebLink != nil }, set: { if !$0 { pendingWebLink = nil } }),
            titleVisibility: .visible
        ) {
            if let link = pendingWebLink {
                Button("Open in Agent Browser") {
                    pendingWebLink = nil
                    store.openAgentBrowser(for: chat.id, url: link.absoluteString)
                }
                Button("Open in Safari") {
                    pendingWebLink = nil
                    UIApplication.shared.open(link)
                }
                Button("Copy Link") {
                    UIPasteboard.general.string = link.absoluteString
                    pendingWebLink = nil
                }
            }
            Button("Cancel", role: .cancel) { pendingWebLink = nil }
        }
        .confirmationDialog(
            "You have \(queuedItems.count) queued message\(queuedItems.count == 1 ? "" : "s")",
            isPresented: $confirmingQueueChoice,
            titleVisibility: .visible
        ) {
            Button("Do Now") {
                Task { await send(now: summary.isRunning, queue: false, bypassQueuePrompt: true) }
            }
            if summary.isRunning {
                Button("Send Next") {
                    Task { await send(now: false, queue: true, sendNext: true, bypassQueuePrompt: true) }
                }
            }
            Button("Add to Queue") {
                Task { await send(now: false, queue: true, bypassQueuePrompt: true) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(summary.isRunning
                 ? "Run this prompt right away (stopping the current turn), send it automatically right after this turn finishes, or add it to the queue?"
                 : "Run this prompt now or add it to the queue?")
        }
        .fullScreenCover(item: $reviewingPDF) { file in MobilePDFViewer(file: file, chat: chat.id) }
        .fullScreenCover(item: $sketch) { request in
            SketchView(request: request) { image, notes in
                if let data = image.pngData() {
                    pendingImages.append(PendingImage(preview: image, upload: .init(name: "Sketch", data: data)))
                }
                // Mark Up's pinned notes, numbered as on the picture, after anything typed.
                if !notes.isEmpty { composerState.add(MobileReviewResult(text: notes, images: []), send: request.sendOnDone) }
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
                if !result.text.isEmpty { composerState.add(MobileReviewResult(text: result.text, images: []), send: false) }
            }
        }
        .photosPicker(isPresented: $choosingPhotos, selection: $photoPicks, maxSelectionCount: 6, matching: .any(of: [.images, .videos]))
        .onChange(of: photoPicks) { _, picks in
            guard !picks.isEmpty else { return }
            Task { await addPhotos(picks) }
        }
        .fileImporter(isPresented: $choosingFiles, allowedContentTypes: [.image, .movie], allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result else { return }
            for url in urls {
                let scoped = url.startAccessingSecurityScopedResource()
                let ext = url.pathExtension.lowercased()
                let utType = UTType(filenameExtension: ext)
                let isVideo = MediaKind.videoExtensions.contains(ext) || utType?.conforms(to: .movie) == true || utType?.conforms(to: .video) == true
                if isVideo {
                    let temp = FileManager.default.temporaryDirectory.appendingPathComponent("file-\(UUID().uuidString).\(ext.isEmpty ? "mp4" : ext)")
                    let copied = (try? FileManager.default.copyItem(at: url, to: temp)) != nil
                    if scoped { url.stopAccessingSecurityScopedResource() }
                    if copied { Task { await addVideo(at: temp, name: url.lastPathComponent) } }
                } else {
                    let data = try? Data(contentsOf: url)
                    if scoped { url.stopAccessingSecurityScopedResource() }
                    if let data { addImage(data, name: url.lastPathComponent) }
                }
            }
        }
        // Images dragged in from Photos or Files (Split View on iPad).
        .dropDestination(for: Data.self) { items, _ in
            let before = pendingImages.count
            for data in items { addImage(data, name: "Image") }
            return pendingImages.count > before
        }
    }

    var body: some View {
        chatBody
        .navigationTitle(chatNavigationTitle)
        .navigationBarTitleDisplayMode(.inline)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { barWidth = $0 }
        .onGeometryChange(for: Bool.self) { $0.safeAreaInsets.trailing >= 40 } action: { hasSideRail = $0 }
        .toolbar { chatToolbar }
        .modifier(WideChatHeader(column: aboutColumn) { titleButton } trailing: {
            HStack(spacing: 8) {
                browserButton
                // Right beside the agent it stops (Shelby, 2026-12-08).
                if summary.isRunning { stopTurnButton }
                modelButton(pill: true)
                // The session's sidebar, right of the model (Shelby, 2026-11-20; was in the rail).
                sidebarButton
            }
        })
        .alert("Restart Thread?", isPresented: $confirmingRestart) {
            Button("Restart Thread") { controlSession(restart: true) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This interrupts any active reply and reconnects this session. History and your draft are kept; send a message to continue.")
        }
        .tint(agentAccent)
        .sheet(isPresented: $showingSettings) {
            if let options = detail?.options {
                ChatSettingsSheet(options: options) { change in perform { try await store.change(change, in: chat.id) } }
                    // The app's own blue, whichever agent: the agent's color stays on its
                    // icons and presets, and orange stays the warning for unrestricted access.
                    .tint(.blue)
                    .presentationDetents(Self.settingsDetents)
            }
        }
        .alert("Sidequest to \(summary.otherAgentLabel)", isPresented: $askingSidequest) {
            TextField("What should \(summary.otherAgentLabel) do?", text: $sidequestTask, axis: .vertical)
            Button("Start Sidequest") {
                let task = sidequestTask.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !task.isEmpty else { return }
                // You stay in this chat; the sidequest shows above the transcript.
                Task {
                    do { _ = try await store.sidequest(from: chat.id, task: task); error = nil; await refresh(force: true) }
                    catch { self.error = error.localizedDescription }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("\(summary.otherAgentLabel) reads this session, does the task in its own sidequest, and its answer comes back here.")
        }
        .sheet(isPresented: $startingWork) {
            MobileWorkStartSheet(summary: summary) { request in
                _ = try await store.startWork(from: chat.id, request)
                await refresh(force: true)
            }
        }
        .confirmationDialog("Link to a Task", isPresented: $linkingTask, titleVisibility: .visible) {
            ForEach(store.latestDesk?.incoming ?? []) { request in
                Button(request.text.count > 60 ? String(request.text.prefix(59)) + "\u{2026}" : request.text) { linkTask(request.id) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { Text("This session does the task you pick, and it moves across the Desk with it.") }
        .alert("Rename Session", isPresented: $renaming) {
            TextField("Title", text: $newTitle)
            Button("Rename") {
                let title = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                if !title.isEmpty { perform { try await store.rename(chat.id, to: title) } }
            }
            Button("Cancel", role: .cancel) {}
        }
        .sheet(item: $promoting) { target in
            ChatPromotionSheet(target: target) { result in history.apply(result) }
        }
        .sheet(isPresented: $editingBrief) {
            MobileBriefEditor(text: $briefText, isSet: !(summary.brief ?? "").isEmpty) { brief in
                perform { try await store.setBrief(chat.id, to: brief) }
            }
        }
        #if DEBUG
        .onChange(of: detail?.revision) {
            if ProcessInfo.processInfo.environment["CHATTERBOX_TEST_SETTINGS"] != nil,
               !showingSettings, detail?.options != nil { showingSettings = true }
        }
        #endif
    }

    private var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                // Not lazy: scrolling up into older rows while a chat opened (and was still being
                // pinned to its newest message) sent SwiftUI's LazyVStack into a layout loop that
                // froze the app at 100% CPU, with or without anchors, scroll tracking, selection
                // or row ids (tests/mobile-scroll testFreezeOnEarlyScroll). A plain stack lays out
                // the at most Companion.itemLimit (300) rows once and never froze.
                VStack(alignment: .leading, spacing: 14) {
                    if let detail {
                        let activeQuestionID = pendingQuestion?.id
                        let visibleItems = detail.items.filter { !($0.kind == .user && $0.isQueued) && $0.id != activeQuestionID }
                        let queuedItems = detail.items.filter { $0.kind == .user && $0.isQueued }
                        if detail.earlierCount > 0 {
                            Text("\(detail.earlierCount) earlier messages are on the Mac.")
                                .font(.caption).foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity)
                        }
                        MobileTranscriptRows(
                            items: visibleItems,
                            chat: chat.id,
                            backend: colorBackend,
                            actions: actions,
                            replyStartIDs: Set(replyStarts),
                            transcriptSpace: Self.transcriptSpace
                        ) { id, y in
                            replyScroll.rowY[id] = y
                        }
                        if let offer = detail.rateLimitRetry, !summary.isRunning {
                            rateLimitRetry(offer)
                        }
                        if summary.isRunning {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text("Working\u{2026}").font(.callout).foregroundStyle(.secondary)
                            }
                            .id("working")
                        }
                        if !queuedItems.isEmpty {
                            let maxQueuedHeight = max(140, (chatHeight > 0 ? chatHeight : UIScreen.main.bounds.height) * 0.5)
                            MobileQueuedMessagesTray(
                                items: queuedItems,
                                isRunning: summary.isRunning,
                                autoResume: detail.autoResumeQueued == true,
                                autoResumePausedReason: detail.autoResumePausedReason,
                                maxHeight: maxQueuedHeight,
                                onToggleAutoResume: { enabled in perform { try await store.setAutoResumeQueued(enabled, in: chat.id) } },
                                onSelectAllAutoSend: { selected in perform { try await store.setAllQueuedAutoSend(selected, in: chat.id) } },
                                onReorder: { ids in perform { try await store.reorderQueued(ids, in: chat.id) } },
                                onSend: { item in perform { try await store.sendQueuedNow(item, in: chat.id) } },
                                onSendNext: { item in perform { try await store.toggleSendNext(item, in: chat.id) } },
                                onSendAll: { perform { try await store.sendAllQueued(in: chat.id) } },
                                onEdit: { recallQueuedItem($0) },
                                onRemove: { item in perform { try await store.removeQueued(item, in: chat.id) } },
                                onClearAll: { perform { try await store.clearAllQueued(in: chat.id) } }
                            )
                            .id("queued-tray")
                        }
                    } else if error == nil && history.problem == nil {
                        ProgressView().frame(maxWidth: .infinity)
                    }
                    if let delayed = store.delayedPrompts[chat.id] {
                        MobileDelayedPromptRow(
                            prompt: delayed,
                            backend: colorBackend,
                            onRecall: { recallDelayedPrompt() },
                            onSendNow: {
                                Task {
                                    await store.flushDelayedPrompt(
                                        for: chat.id,
                                        now: false,
                                        onDelivered: { history.apply($0); pinRequests += 1; error = nil },
                                        onError: { error = $0 }
                                    )
                                }
                            }
                        )
                        .id("delayed-\(delayed.id)")
                    }
                    let offlineItems = store.offlineQueued(for: chat.id)
                    if !offlineItems.isEmpty {
                        MobileOfflineQueueTray(
                            items: offlineItems,
                            isFlushing: store.flushingOfflineQueue,
                            onRetry: { Task { await store.flushOfflineQueue() } },
                            onEdit: { id in
                                store.recallOfflineQueued(id)
                                composing = true
                            },
                            onRemove: { store.removeOfflineQueued($0) }
                        )
                        .id("offline-queued-tray")
                    }
                    if let error = error ?? history.problem { MobileProblemCard(error) }
                    // Include the bottom margin in the target, so scrolling reaches the true end.
                    Color.clear.frame(height: 1).padding(.bottom, 16).id("bottom")
                        // Before iOS 18 there's no scroll geometry: row appearance stands in for it
                        // (lazy rows, so it can mean prefetched rather than visible).
                        .onAppear { if !Self.measuresScroll { atBottom = true } }
                        .onDisappear { if !Self.measuresScroll { atBottom = false } }
                }
                .padding(.horizontal, 16).padding(.top, 16)
                // A readable width on iPad, centered.
                .frame(maxWidth: 760)
                .frame(maxWidth: .infinity)
                .coordinateSpace(name: Self.transcriptSpace)
            }
            .accessibilityIdentifier("chatTranscript")
            .modifier(NearBottom(report: { near in
                atBottom = near
            }, settled: { near in
                guard scrollWork.dragging else { return }
                scrollWork.dragging = false
                atBottom = near
                // A drag toward older messages means "let me read", even if it ends inside
                // the bottom tolerance. Resume only when the reader deliberately returns.
                followingNewest = near && scrollWork.towardNewest
            }, onViewportTop: { topY in
                replyScroll.viewportTopY = topY
                replyScroll.hasViewport = true
            }, onScrollActivity: { active in
                handleScrollActivity(active: active)
            }))
            // Reading takes over until the reader returns to the end or explicitly jumps there.
            .simultaneousGesture(DragGesture(minimumDistance: 10).onChanged { drag in
                scrollWork.generation += 1
                scrollWork.dragging = true
                scrollWork.towardNewest = drag.translation.height < 0
                followingNewest = false
                replyScroll.clearPendingJump()
                handleScrollActivity(active: true)
            }.onEnded { _ in
                // On modern iOS use the actual settled geometry, after deceleration. The
                // last Boolean delivered during a drag can still describe the old viewport.
                if !Self.measuresScroll {
                    scrollWork.dragging = false
                    followingNewest = atBottom && scrollWork.towardNewest
                    handleScrollActivity(active: false)
                }
            })
            .modifier(TranscriptAnchors(following: followingNewest))
            .scrollDismissesKeyboard(.interactively)
            .refreshable { await refresh(force: true) }
            // New messages follow only if you're at the end (or it's just opened), so scrolling
            // up to read isn't undone by the next update.
            .onChange(of: detail?.revision) {
                prefetchNewestGridMedia()
                replyScroll.prune(keeping: Set(replyStarts))
                if !pinnedLoaded, detail != nil {
                    pinnedLoaded = true
                    pin(proxy, for: 1.5)
                } else if followingNewest {
                    pin(proxy, for: 1.0)
                }
            }
            .onAppear {
                prefetchNewestGridMedia()
                if opened {
                    if followingNewest { pin(proxy, for: 1.5) }
                    return
                }
                opened = true
                // A prefetched or cached detail is already covered by this opening pin.
                // Otherwise its first subsequent update (often a send) looks like first load.
                pinnedLoaded = detail != nil
                pin(proxy, for: 1.5)
            }
            .onDisappear {
                scrollWork.generation += 1
                scrollWork.dragging = false
                keyboardVisible = false
                replyScrollHideTask?.cancel()
                replyScrollHideTask = nil
                showReplyScrollButton = false
            }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
                keyboardVisible = true
            }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
                keyboardVisible = false
            }
            // Above the message box: a hide-keyboard pill while the keyboard is open, beside the
            // scroll-down button when scrolled away from the newest messages.
            .overlay(alignment: .bottomTrailing) {
                HStack(spacing: 0) {
                    if keyboardShown {
                        Button {
                            dismissKeyboard()
                        } label: {
                            Image(systemName: "keyboard.chevron.compact.down")
                                .font(.system(size: 13, weight: .semibold))
                                .frame(width: 38, height: 32)
                                .background(.regularMaterial, in: Capsule())
                                .overlay(Capsule().strokeBorder(Color.primary.opacity(0.12)))
                                .shadow(color: .black.opacity(0.18), radius: 5, y: 2)
                                .frame(width: 44, height: 44)
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .transition(.scale(scale: 0.6).combined(with: .opacity))
                        .accessibilityLabel("Hide keyboard")
                        .accessibilityHint("Closes the keyboard")
                        .accessibilityIdentifier("dismiss-keyboard")
                    }
                    if !atBottom || !followingNewest, detail != nil {
                        Button {
                            dismissKeyboard()
                            pin(proxy, for: 0.8)
                        } label: {
                            Image(systemName: "arrow.down")
                                .font(.system(size: 13, weight: .semibold))
                                .frame(width: 32, height: 32)
                                .background(.regularMaterial, in: Circle())
                                .overlay(Circle().strokeBorder(Color.primary.opacity(0.12)))
                                .shadow(color: .black.opacity(0.18), radius: 5, y: 2)
                                .frame(width: 44, height: 44)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .transition(.scale(scale: 0.6).combined(with: .opacity))
                        .accessibilityLabel("Scroll to newest message")
                        .accessibilityHint("Jumps to the end of the session")
                    }
                }
                .padding(.trailing, 8)
                .padding(.bottom, 6)
                .animation(.easeOut(duration: 0.18), value: atBottom)
                .animation(.easeOut(duration: 0.18), value: followingNewest)
                .animation(.easeOut(duration: 0.18), value: keyboardShown)
            }
            // Its counterpart on the left: jump to the start of the current reply, then step back
            // through earlier turns one reply at a time (Shelby, 2026-11-20 & 2026-12-05).
            // Scales/fades in when the session is scrolled and out after 2s idle.
            .overlay(alignment: .bottomLeading) {
                let starts = replyStarts
                Group {
                    if !starts.isEmpty && showReplyScrollButton {
                        Button {
                            let target = replyScroll.nextTarget(in: starts, firstItem: detail?.items.first?.id)
                            if target != nil { followingNewest = false }
                            dismissKeyboard()
                            revealReplyScrollButtonBriefly()
                            guard let target else { return }
                            scrollWork.generation += 1
                            withAnimation(.easeInOut(duration: 0.3)) { proxy.scrollTo(target, anchor: .top) }
                        } label: {
                            Image(systemName: "arrow.up")
                                .font(.system(size: 13, weight: .semibold))
                                .frame(width: 32, height: 32)
                                .background(.regularMaterial, in: Circle())
                                .overlay(Circle().strokeBorder(Color.primary.opacity(0.12)))
                                .shadow(color: .black.opacity(0.18), radius: 5, y: 2)
                                .frame(width: 44, height: 44)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        // Scales and fades in and out, as ↓ on the right does.
                        .transition(.scale(scale: 0.6).combined(with: .opacity))
                        .accessibilityLabel("Start of reply")
                        .accessibilityHint("Jumps to the top of this reply, or the previous reply")
                        .accessibilityIdentifier("scroll-reply-start")
                    }
                }
                .padding(.leading, 8)
                .padding(.bottom, 6)
                .animation(.easeOut(duration: 0.18), value: showReplyScrollButton)
            }
            .onChange(of: pinRequests) { pin(proxy, for: 1.5) }
            // About's Outputs: the message a file or draft is in.
            .onChange(of: revealRequest) { _, id in
                guard let id else { return }
                revealRequest = nil
                followingNewest = false
                scrollWork.generation += 1
                replyScroll.clearPendingJump()
                withAnimation(.easeInOut(duration: 0.3)) { proxy.scrollTo(id, anchor: .top) }
            }
            // The message box resizing the list: keep a reader at the end there, not one above it.
            .onChange(of: layoutRequests) { if followingNewest { pin(proxy, for: 1.5) } }
            .onChange(of: composing) { if followingNewest { pin(proxy, for: 1.5) } }
            .onChange(of: scenePhase) { _, phase in
                guard phase == .active else { return }
                // App/overlay return must not take a reader away from older messages.
                // First-load handling remains with the revision observer above.
                if followingNewest { pin(proxy, for: 1.5) }
            }
            #if DEBUG
            // Simulator tests: scroll to the top, then tap the button.
            .task(id: detail != nil) {
                guard detail != nil, ProcessInfo.processInfo.environment["CHATTERBOX_TEST_SCROLL_BUTTON"] != nil else { return }
                try? await Task.sleep(for: .seconds(4))
                proxy.scrollTo(detail?.items.first?.id, anchor: .top)
                try? await Task.sleep(for: .seconds(6))
                pin(proxy, for: 0.8)
            }
            #endif
        }
    }

    private static let measuresScroll: Bool = { if #available(iOS 18, *) { true } else { false } }()

    private func handleScrollActivity(active: Bool) {
        if active {
            replyScrollHideTask?.cancel()
            replyScrollHideTask = nil
            if !showReplyScrollButton {
                withAnimation(.easeOut(duration: 0.18)) { showReplyScrollButton = true }
            }
        } else if showReplyScrollButton {
            scheduleReplyScrollButtonHide()
        }
    }

    private func revealReplyScrollButtonBriefly() {
        if !showReplyScrollButton {
            withAnimation(.easeOut(duration: 0.18)) { showReplyScrollButton = true }
        }
        scheduleReplyScrollButtonHide()
    }

    /// How long ↑ stays after scrolling stops (Shelby, 2026-12-08: 2 s). Tests that tap it after
    /// opening the keyboard give it longer, since each XCUITest step waits for the app to settle.
    private static let replyButtonIdle: Double = ProcessInfo.processInfo.environment["CHATTERBOX_TEST_REPLY_BUTTON_IDLE"].flatMap(Double.init) ?? 2

    private func scheduleReplyScrollButtonHide() {
        replyScrollHideTask?.cancel()
        replyScrollHideTask = Task {
            try? await Task.sleep(for: .seconds(Self.replyButtonIdle))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.18)) { showReplyScrollButton = false }
        }
    }

    /// Scrolls to the newest message, again a few times while lazy rows get measured. Only the
    /// newest request can run; a reader drag cancels the whole batch.
    private func dismissKeyboard() {
        composing = false
        keyboardVisible = false
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }

    private func pin(_ proxy: ScrollViewProxy, for seconds: Double) {
        followingNewest = true
        replyScroll.clearPendingJump()
        scrollWork.request += 1
        let work = scrollWork, generation = work.generation
        let request = work.request
        for delay in [0, 0.05, 0.15, 0.35, 0.7, 1.1] where delay <= seconds + 0.05 {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                guard work.generation == generation, work.request == request else { return }
                var instant = Transaction()
                instant.disablesAnimations = true
                withTransaction(instant) {
                    proxy.scrollTo("bottom", anchor: .bottom)
                }
            }
        }
    }

    /// Wide (an open Duo, beside the list): the chat's bar is the app's own, with the list
    /// shelf's button and the title. The system bar's title came out blank in an open Duo's
    /// portrait split (the button was there, its text wasn't), glass or no glass.
    private struct WideChatHeader<Title: View, Trailing: View>: ViewModifier {
        let column: MobileAboutColumn?
        @ViewBuilder var title: Title
        @ViewBuilder var trailing: Trailing
        func body(content: Content) -> some View {
            if let column {
                content
                    .safeAreaInset(edge: .top, spacing: 0) {
                        // The shelf's button, then the name on the left; the model pill at the
                        // right end (Shelby, 2026-11-20).
                        HStack(spacing: 8) {
                            if column.listShelf {
                                Button { withAnimation(.snappy(duration: 0.25)) { column.listShown.toggle() } } label: {
                                    Image(systemName: "sidebar.left").font(.system(size: 18, weight: .medium))
                                        .frame(width: 40, height: 40).contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Sessions")
                                .accessibilityIdentifier("list-shelf-button")
                            }
                            title
                            Spacer(minLength: 12)
                            trailing
                        }
                        .padding(.horizontal, 12)
                        .frame(height: ChatListView.conversationBarHeight)
                        .frame(maxWidth: .infinity)
                        .background(.bar)
                    }
                    .toolbar(.hidden, for: .navigationBar)
            } else {
                content
            }
        }
    }

    /// Narrow: the name on the left and the model's pill on the right, across the bar (Shelby,
    /// 2026-11-20; they were stacked in the middle).
    @ViewBuilder private var chatTitle: some View {
        if hasSideRail {
            HStack(spacing: 6) {
                titleButton.layoutPriority(1)
                Spacer(minLength: 4)
                browserButton
                // Right beside the agent it stops (Shelby, 2026-12-08).
                if summary.isRunning { stopTurnButton }
                // The same pill as the open Duo's (Shelby, 2026-11-20).
                modelButton(pill: true)
            }
            // As wide as the bar allows: iOS starts it at the bar's leading margin, so this leaves
            // room for the sidebar's button on the right (measured on the closed Duo, 2026-11-20).
            .frame(width: barWidth > 160 ? barWidth - 88 : nil)
        } else {
            // A plain iPhone: Back and three buttons share the bar, so the name over the model,
            // centered between them.
            VStack(spacing: 0) {
                titleButton
                modelButton(pill: false)
            }
        }
    }

    /// Stops the active turn from the top-right of the session header: a plain white icon like
    /// the globe beside it (Shelby, 2026-12-08; it was a red disc).
    private var stopTurnButton: some View {
        Button { controlSession(restart: false) } label: {
            Image(systemName: "stop.circle")
                .font(.system(size: 19, weight: .medium))
                .foregroundStyle(.primary)
                .frame(width: 34, height: 34)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(controllingSession)
        .accessibilityLabel("Stop")
        .accessibilityIdentifier("header-stop-turn")
    }

    /// Permanent shortcut to the Mac's persistent Agent Browser, directly left of the provider icon.
    private var browserButton: some View {
        Button { store.openAgentBrowser(for: chat.id) } label: {
            Image(systemName: "globe")
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(.primary)
                .frame(width: 34, height: 34)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Agent Browser")
        .accessibilityIdentifier("header-browser")
    }

    /// Opens or closes the session's sidebar (About).
    private var sidebarButton: some View {
        Button { toggleAbout() } label: {
            Image(systemName: "sidebar.right").font(.system(size: 18, weight: .medium))
                .foregroundStyle(aboutShown ? Color.accentColor : Color.primary)
                .frame(width: 36, height: 36).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(aboutShown ? "Hide Session Sidebar" : "Session Sidebar")
        .accessibilityIdentifier("header-sidebar")
    }

    /// Tap the name for About this thread: its status and model, where it works, its task
    /// and work threads, what it made, its notes and tools.
    private var titleButton: some View {
        let headerAssistant = store.latestDesk?.assistants?.first(where: { $0.sessionID == chat.id })
        return Button { toggleAbout() } label: {
            HStack(spacing: 6) {
                if let headerAssistant {
                    MobileAssistantAvatar(assistant: headerAssistant, size: 24)
                }
                Text(summary.project ?? summary.title).font(.headline).lineLimit(1).foregroundStyle(.primary)
                Image(systemName: aboutShown ? "chevron.up" : "chevron.down")
                    .font(.system(size: 8, weight: .bold)).foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(summary.project ?? summary.title), About this session")
        .accessibilityHint(workingCount > 0 ? "\(workingCount) work threads working" : "")
        .accessibilityIdentifier("chat-title")
    }

    private var agentIconName: String { (Backend(rawValue: summary.backend) ?? .claude).iconName }

    /// The agent's logo: tap for Session Settings (Shelby, 2026-12-01; was the model/effort text
    /// pill). On plain iPhones, the compact text line stays under the centered title.
    private func modelButton(pill: Bool) -> some View {
        Button { if detail?.options != nil { showingSettings = true } } label: {
            if pill {
                HStack(spacing: 4) {
                    if isBedrock {
                        Image(systemName: "cloud.fill")
                            .font(.system(size: 15, weight: .medium))
                    } else {
                        Image(agentIconName)
                            .resizable().scaledToFit()
                            .frame(width: 17, height: 17)
                    }
                    MobileWorkingPill(count: workingCount)
                }
                .foregroundStyle(agentAccent)
                .padding(.horizontal, workingCount > 0 ? 10 : 0)
                .frame(minWidth: 34, minHeight: 34)
                .background(Capsule().fill(agentAccent.opacity(0.1)))
                .overlay(Capsule().strokeBorder(agentAccent, lineWidth: 1))
                .contentShape(Capsule())
            } else {
                HStack(spacing: 4) {
                    if let line = ChatSettingsLabels.chip(detail?.options) ?? detail?.settings { Text(line).lineLimit(1) }
                    MobileWorkingPill(count: workingCount)
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
                .contentShape(Capsule())
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Model: " + (ChatSettingsLabels.chip(detail?.options) ?? detail?.settings ?? Backend.label(summary.backend)))
        .accessibilityHint("Opens Session Settings")
        .accessibilityIdentifier("chat-model-line")
    }

    @ToolbarContentBuilder
    private var chatToolbar: some ToolbarContent {
            // The title on no glass of its own: in an open Duo's portrait split, text on the
            // bar's glass came out blank (the button was there and tappable, with no text).
            if #available(iOS 26, *) {
                ToolbarItem(placement: .principal) { chatTitle }.sharedBackgroundVisibility(.hidden)
            } else {
                ToolbarItem(placement: .principal) { chatTitle }
            }
            // Narrow (a closed Duo's rail): Session Settings, its ⋯ actions, Feedback. Wide there's
            // nothing here: iOS folded these into a floating pill over the chat, and each is
            // elsewhere (the title opens About, which has the actions; the model is under the
            // title; Feedback is on the list's bar).
            if aboutColumn == nil {
                if !hasSideRail {
                    ToolbarItem(placement: .topBarTrailing) { browserButton }
                }
                if !hasSideRail, summary.isRunning {
                    ToolbarItem(placement: .topBarTrailing) { stopTurnButton }
                }
                // The sidebar's button where the agent's glyph was (Shelby, 2026-11-20): the
                // model text opens Session Settings.
                ToolbarItem(placement: .topBarTrailing) { sidebarButton }
                ToolbarItem(placement: .topBarTrailing) { chatMenu }
            }
    }

    /// The session's ⋯ items: its menu here, and the open Duo's rail menu (MobileRail).
    @ViewBuilder private var chatMenuItems: some View {
            Button { Task { await refresh(force: true) } } label: {
                Label("Refresh Session", systemImage: "arrow.clockwise")
            }
            .disabled(history.refreshing)
            Button { controlSession(restart: false) } label: { Label("Stop Reply", systemImage: "stop.circle") }
                .disabled(!summary.isRunning || controllingSession)
            Button { confirmingRestart = true } label: { Label("Restart Thread", systemImage: "arrow.triangle.2.circlepath") }
                .disabled(detail == nil || controllingSession)
            if let sessionControlStatus { Text(sessionControlStatus) }
            if summary.worktreeBranch == nil, summary.sidechatOf == nil {
                Button {
                    let pin = summary.pinnedRank == nil
                    Task { try? await store.setPinned(chat.id, pin); history.refresh(in: store, force: true) }
                } label: {
                    Label(summary.pinnedRank == nil ? "Pin to Top" : "Unpin", systemImage: summary.pinnedRank == nil ? "pin" : "pin.slash")
                }
            }
            Button { newTitle = summary.title; renaming = true } label: { Label("Rename", systemImage: "pencil") }
            if !summary.isSidequest, summary.workOf == nil, detail?.isArchived != true {
                Button { startingWork = true } label: { Label("Start a Work Thread\u{2026}", systemImage: "arrow.triangle.branch") }
                    .accessibilityIdentifier("menu-start-work")
            }
            taskMenuItems
            if summary.canPromote == true, detail?.isArchived != true {
                Button { promoting = .init(chat: summary, kind: .studio) } label: { Label("Move to Studio…", systemImage: "paintpalette") }
                    .disabled(summary.isRunning || controllingSession)
                Button { promoting = .init(chat: summary, kind: .project) } label: { Label("Make Project…", systemImage: "folder.badge.plus") }
                    .disabled(summary.isRunning || controllingSession)
            }
            if detail?.canFork == true {
                Button { forkChat() } label: { Label("Fork", systemImage: "arrow.triangle.branch") }
            }
            Divider()
            if detail?.isArchived == true {
                Button { perform { try await store.setArchived(false, chat: chat.id) } } label: {
                    Label("Unarchive", systemImage: "tray.and.arrow.up")
                }
            } else {
                Button(role: .destructive) {
                    Task {
                        do { _ = try await store.setArchived(true, chat: chat.id); closeChat(); await store.loadChats() }
                        catch { self.error = error.localizedDescription }
                    }
                } label: {
                    Label("Archive", systemImage: "archivebox")
                }
            }
    }

    private var chatMenu: some View {
        Menu {
            chatMenuItems
        } label: {
            Image(systemName: "ellipsis")
        }
        .accessibilityLabel("Session Menu")
    }

    // MARK: - About this thread

    private var aboutShown: Bool { aboutColumn?.isOpen ?? showingAbout }
    /// Its work threads running now, for the pill under the title.
    private var workingCount: Int { (detail?.work ?? []).filter { $0.state == "working" }.count }

    private func toggleAbout() {
        // Opening the sidebar puts the keyboard away, so the panel has the room (Shelby, 2026-11-20).
        if !aboutShown { UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil) }
        if let aboutColumn { withAnimation(.snappy(duration: 0.25)) { aboutColumn.isOpen.toggle() } }
        else { withAnimation(.snappy(duration: 0.28)) { showingAbout.toggle() } }
    }

    private var aboutPanel: some View {
        MobileAboutPanel(summary: summary, detail: detail, chats: store.chatList?.groups.flatMap(\.chats) ?? [], perform: handleAbout)
    }

    /// What About asked for. The drop-down closes first, so a sheet can open in its place.
    private func handleAbout(_ action: MobileAboutAction) {
        if aboutColumn == nil, !staysOpen(action) { showingAbout = false }
        switch action {
        case .settings: showingSettings = true
        case .brief: briefText = summary.brief ?? ""; editingBrief = true
        case .sidequest: sidequestTask = ""; askingSidequest = true
        case .startWork: startingWork = true
        case .linkTask: linkingTask = true
        case .makeTask: deskChange { try await store.makeTask(chat.id) }
        case .unlinkTask(let task): deskChange { try await store.unlinkDesk(task) }
        case .change(let change): perform { try await store.change(change, in: chat.id) }
        case .terminal:
            // A `!` command runs in the session's folder on the Mac.
            if draft.isEmpty { draft = "!" }
            composing = true
        case .reveal(let item): revealRequest = item
        case .refresh: Task { await refresh(force: true) }
        case .stopReply: controlSession(restart: false)
        case .restart: confirmingRestart = true
        case .togglePin:
            let pin = summary.pinnedRank == nil
            Task { try? await store.setPinned(chat.id, pin); history.refresh(in: store, force: true) }
        case .rename: newTitle = summary.title; renaming = true
        case .moveToStudio: promoting = .init(chat: summary, kind: .studio)
        case .makeProject: promoting = .init(chat: summary, kind: .project)
        case .fork: forkChat()
        case .unarchive: perform { try await store.setArchived(false, chat: chat.id) }
        case .archive:
            Task {
                do { _ = try await store.setArchived(true, chat: chat.id); closeChat(); await store.loadChats() }
                catch { self.error = error.localizedDescription }
            }
        case .open(let other):
            // Wide, a work thread or sidechat of this session peeks in the right-hand column
            // (as on the Mac); anything else, or on a narrow phone, opens in its place.
            if let aboutColumn, [other.workOf, other.sidechatOf, other.sidequestOf].contains(chat.id) {
                aboutColumn.peek = other
                aboutColumn.isOpen = true
            } else { open(other) }
        }
    }

    /// Changes made in place (the model, the Desk task) leave the drop-down open.
    private func staysOpen(_ action: MobileAboutAction) -> Bool {
        switch action {
        case .change, .makeTask, .unlinkTask: true
        default: false
        }
    }

    /// The Desk task this session carries, if the Mac keeps tasks.
    private var carriedTask: Companion.DeskTask? {
        store.latestDesk?.linked?.first { $0.chatID == chat.id && $0.completedAt == nil }
    }

    /// Make This a Task, Link to a Task, or Unlink (plans/work-threads.md); nothing from a Mac
    /// older than tasks, or for a sidequest.
    @ViewBuilder private var taskMenuItems: some View {
        if store.latestDesk?.linked != nil, !summary.isSidequest, detail?.isArchived != true {
            if let task = carriedTask {
                Button { deskChange { try await store.unlinkDesk(task.id) } } label: { Label("Unlink from Task", systemImage: "link") }
                    .accessibilityIdentifier("menu-unlink-task")
            } else {
                // Without a task, a session reports to the Desk only when put on it.
                if let followed = store.latestDesk?.followed {
                    Toggle(isOn: Binding(get: { followed.contains(chat.id) },
                                         set: { on in deskChange { try await store.followDesk(chat.id, on) } })) {
                        Label("Show on the Desk", systemImage: "lamp.desk")
                    }
                    .accessibilityIdentifier("menu-show-on-desk")
                }
                Button { deskChange { try await store.makeTask(chat.id) } } label: { Label("Make This a Task", systemImage: "checklist") }
                    .accessibilityIdentifier("menu-make-task")
                if !(store.latestDesk?.incoming ?? []).isEmpty {
                    Button { linkingTask = true } label: { Label("Link to a Task\u{2026}", systemImage: "link.badge.plus") }
                        .accessibilityIdentifier("menu-link-task")
                }
            }
        }
    }

    private func linkTask(_ task: UUID) {
        deskChange { try await store.linkDesk(task, to: chat.id) }
    }

    /// A Desk change from this session's menu; problems show as the session's.
    private func deskChange(_ call: @escaping () async throws -> Companion.Desk) {
        Task {
            do { _ = try await call(); error = nil } catch { self.error = error.localizedDescription }
        }
    }

    private func forkChat() {
        Task {
            do {
                open(try await store.fork(chat.id).summary)
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    // MARK: - Actions

    /// "USA Archery › Deploy the site", as the Desk names it: the Studio or project, then the session.
    private var approvalContext: String {
        let group = store.chatList?.groups.first { $0.chats.contains { $0.id == chat.id } }
        let place = summary.project ?? (group?.kind == .studio ? group?.title : nil)
        let title = summary.worktreeBranch ?? summary.title
        return place.map { $0 == title ? title : "\($0) \u{203A} \(title)" } ?? title
    }

    /// Batch-fetches multi-image grids (2+ stills) in the newest few messages in a single HTTP
    /// round-trip so grid cards snap in together over 5G+/Tailscale instead of opening 8 sockets.
    private func prefetchNewestGridMedia() {
        #if DEBUG
        if ProcessInfo.processInfo.environment["CHATTERBOX_TEST_IMAGE_VISIBILITY"] == "missing" { return }
        #endif
        guard MobileAppState.shared.isActive, let items = detail?.items, !items.isEmpty else { return }
        for item in items.suffix(4) {
            let stills = item.attachments.filter { $0.isImage && ($0.name as NSString).pathExtension.lowercased() != "gif" }
            if stills.count > 1 {
                store.prefetchMediaBatch(stills, in: chat.id)
            }
        }
    }

    private var actions: ItemActions {
        ItemActions(
            decide: { item, decision in perform { try await store.decide(decision, item: item, in: chat.id) } },
            answer: { item, answers in perform { try await store.answer(answers, item: item, in: chat.id) } },
            sendQueuedNow: { item in perform { try await store.sendQueuedNow(item, in: chat.id) } },
            editItem: { item, text in perform { try await store.editItem(item, in: chat.id, text: text) } },
            markUp: { image in sketch = SketchRequest(background: image) },
            send: { text in
                let generation = scrollWork.generation
                perform {
                    let result = try await store.send(text, images: [], now: false, to: chat.id)
                    if scrollWork.generation == generation { pinRequests += 1 }
                    return result
                }
            },
            context: approvalContext
        )
    }

    /// Runs a call to the Mac and shows the chat as it comes back.
    private func controlSession(restart: Bool) {
        guard !controllingSession else { return }
        controllingSession = true
        sessionControlStatus = restart ? "Restarting…" : "Stopping…"
        Task {
            defer { controllingSession = false }
            do {
                let result = restart ? try await store.restart(chat.id) : try await store.stop(chat.id)
                history.apply(result)
                sessionControlStatus = restart ? "Thread restarted. History kept." : "Stop requested."
                error = nil
            } catch {
                sessionControlStatus = nil
                self.error = error.localizedDescription
            }
        }
    }

    private func perform(_ call: @escaping () async throws -> Companion.ChatDetail) {
        Task {
            do {
                history.apply(try await call())
                error = nil
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func refresh(force: Bool = false) async {
        guard !Task.isCancelled else { return }
        await history.refresh(in: store, force: force).value
    }

    private var canSend: Bool {
        !sending && !retryingRateLimit && (!draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !pendingImages.isEmpty)
    }

    private var canQueue: Bool {
        canSend && !draft.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("!")
    }

    private var defaultsToQueue: Bool {
        summary.isRunning && !draft.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("!")
    }

    private func rateLimitRetry(_ offer: Companion.RateLimitRetry) -> some View {
        let target = Backend.label(offer.backend)
        let source = offer.backend == "codex" ? "Claude" : "Codex"
        return VStack(alignment: .leading, spacing: 10) {
            Text("\(source) is rate-limited. Try \(target) instead.")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                guard !retryingRateLimit, !sending else { return }
                retryingRateLimit = true
                Task {
                    defer { retryingRateLimit = false }
                    do {
                        history.apply(try await store.retryRateLimit(offer, in: chat.id))
                        pinRequests += 1
                        error = nil
                    } catch { self.error = error.localizedDescription }
                }
            } label: {
                HStack(spacing: 8) {
                    if retryingRateLimit { ProgressView().controlSize(.small) }
                    Text("Switch to \(target) and ask again")
                }
            }
            .buttonStyle(.bordered)
            .tint(MobileConversationStyle.accent(for: offer.backend))
            .disabled(retryingRateLimit || sending || history.isCached || store.isStale)
            .accessibilityIdentifier("rate-limit-retry")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("rate-limit-suggestion")
    }

    private func registerRail() {
        guard aboutColumn != nil, !railTab.isEmpty else { MobileRail.shared.hide(chat.id, in: railTab); return }
        MobileRail.shared.show(.init(chat: chat.id, back: closeChat, settings: { showingSettings = true }, about: { toggleAbout() },
                                     backend: colorBackend, menu: AnyView(chatMenuItems.environment(store))), in: railTab)
    }

    /// Ordered start IDs (oldest → newest) for every assistant reply turn in the loaded transcript.
    private var replyStarts: [UUID] {
        guard let items = detail?.items else { return [] }
        return Self.replyStarts(in: items.filter { !($0.kind == .user && $0.isQueued) })
    }

    static func replyStarts(in items: [Companion.Item]) -> [UUID] {
        var starts: [UUID] = []
        let userIndices = items.indices.filter { items[$0].kind == .user }
        // If earlier messages were trimmed off the top, keep any leading assistant reply reachable.
        if let firstUser = userIndices.first, firstUser > 0 {
            if let leading = items[..<firstUser].first(where: { $0.kind == .assistant })?.id {
                starts.append(leading)
            }
        } else if userIndices.isEmpty {
            if let leading = items.first(where: { $0.kind == .assistant })?.id {
                starts.append(leading)
            }
        }
        for (offset, u) in userIndices.enumerated() {
            let end = (offset + 1 < userIndices.count) ? userIndices[offset + 1] : items.count
            let slice = items[(u + 1)..<end]
            guard !slice.isEmpty else { continue }
            if let assistant = slice.first(where: { $0.kind == .assistant })?.id {
                starts.append(assistant)
            } else if let first = slice.first(where: { $0.kind != .notice })?.id ?? slice.first?.id {
                starts.append(first)
            }
        }
        return starts
    }

    private func markChatSeen() {
        MobileSeenReplies.shared.markSeen(chat.id)
        store.markSeen(chat.id)
    }

    private func sendIfPending() {
        guard composerState.sendPending else { return }
        composerState.sendPending = false
        Task { await send() }
    }

    private func recallDelayedPrompt() {
        guard let recalled = store.recallDelayedPrompt(for: chat.id) else { return }
        draft = SendDelayPreference.combine(recalled.text, with: draft)
        if !recalled.images.isEmpty {
            pendingImages.insert(contentsOf: recalled.images, at: 0)
        }
        composing = true
    }

    private func recallQueuedItem(_ item: Companion.Item) {
        if !item.text.isEmpty {
            draft = SendDelayPreference.combine(item.text, with: draft)
        }
        perform { try await store.removeQueued(item.id, in: chat.id) }
        composing = true
    }

    /// `now`: stop the agent and send this right away, instead of adding it to the reply.
    /// `queue`: append directly to the waiting queue without starting a turn.
    /// `sendNext`: when queuing while running, arm this message to auto-send right after the active turn ends.
    private func send(now: Bool = false, queue: Bool = false, sendNext: Bool = false, bypassQueuePrompt: Bool = false) async {
        guard !retryingRateLimit else { return }
        let state = composerState
        let rawText = state.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawImages = state.images
        guard !rawText.isEmpty || !rawImages.isEmpty else { return }

        if !now, !queue, SendDelayPreference.isEnabled, !rawText.hasPrefix("!") {
            state.text = ""
            state.images = []
            let generation = scrollWork.generation
            store.stageDelayedPrompt(
                for: chat.id,
                text: rawText,
                images: rawImages,
                seconds: SendDelayPreference.seconds,
                onDelivered: { result in
                    history.apply(result)
                    if scrollWork.generation == generation { pinRequests += 1 }
                    error = nil
                },
                onError: { error = $0 }
            )
            if scrollWork.generation == generation { pinRequests += 1 }
            return
        }

        if !queue, store.delayedPrompts[chat.id] != nil {
            state.text = ""
            state.images = []
            let generation = scrollWork.generation
            await store.flushDelayedPrompt(
                for: chat.id,
                appendingText: rawText,
                images: rawImages,
                now: now && summary.isRunning,
                onDelivered: { result in
                    history.apply(result)
                    if scrollWork.generation == generation { pinRequests += 1 }
                    error = nil
                },
                onError: { error = $0 }
            )
            return
        }

        guard let submission = state.beginSend() else { return }
        let generation = scrollWork.generation
        let trimmedSubmission = submission.text.trimmingCharacters(in: .whitespacesAndNewlines)
        // If offline items are already waiting for this chat, append in FIFO order right away and try flushing.
        if !trimmedSubmission.hasPrefix("!"), !store.offlineQueued(for: chat.id).isEmpty {
            state.finish(submission)
            store.enqueueOffline(text: trimmedSubmission, images: submission.images.map(\.upload), for: chat.id)
            if scrollWork.generation == generation { pinRequests += 1 }
            error = nil
            Task { await store.flushOfflineQueue() }
            return
        }
        do {
            let result = try await store.send(trimmedSubmission,
                                              images: submission.images.map(\.upload), now: now, queue: queue, sendNext: sendNext, to: chat.id)
            state.finish(submission)
            history.apply(result)
            // Follow the actual message, after it exists. A reader who dragged while the send
            // was in flight keeps their chosen position instead.
            if scrollWork.generation == generation { pinRequests += 1 }
            error = nil
        } catch let mobileError as MobileError where mobileError.isUnreachable && !trimmedSubmission.hasPrefix("!") {
            // Mac is unreachable: hold on-device so it's never forgotten, and push to the Mac's Queue on reconnect.
            state.finish(submission)
            store.enqueueOffline(text: trimmedSubmission, images: submission.images.map(\.upload), for: chat.id)
            if scrollWork.generation == generation { pinRequests += 1 }
            self.error = nil
        } catch {
            state.finish(submission, failed: true)
            self.error = error.localizedDescription
        }
    }

    /// Photos and videos from the library.
    private func addPhotos(_ picks: [PhotosPickerItem]) async {
        for pick in picks {
            let isVideo = pick.supportedContentTypes.contains { $0.conforms(to: .movie) || $0.conforms(to: .video) }
            if isVideo {
                if let movie = try? await pick.loadTransferable(type: PickedMovie.self) {
                    let ext = movie.url.pathExtension.isEmpty ? "mov" : movie.url.pathExtension
                    await addVideo(at: movie.url, name: "Video.\(ext)")
                } else {
                    error = "Couldn't load that video from Photos."
                }
            } else if let data = try? await pick.loadTransferable(type: Data.self) {
                addImage(data, name: "Photo")
            }
        }
        photoPicks = []
    }

    /// Compresses large videos to 720p MP4 if needed, extracts a preview thumbnail, and queues for send.
    private func addVideo(at url: URL, name: String) async {
        preparingVideo = true
        defer {
            preparingVideo = false
            try? FileManager.default.removeItem(at: url)
        }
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

        let ext = (name as NSString).pathExtension.lowercased()
        let rawSize = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        let directLimit = 20 * 1024 * 1024
        let maxUploadBytes = 55 * 1024 * 1024

        var uploadURL = url
        var finalName = MediaKind.videoExtensions.contains(ext) ? name : ((name as NSString).deletingPathExtension.isEmpty ? "Video" : (name as NSString).deletingPathExtension) + ".mp4"
        var exportedURL: URL?
        defer { if let exportedURL { try? FileManager.default.removeItem(at: exportedURL) } }

        if rawSize == 0 || rawSize > directLimit || !MediaKind.videoExtensions.contains(ext) {
            if let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPreset1280x720)
                ?? AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetMediumQuality) {
                let out = FileManager.default.temporaryDirectory.appendingPathComponent("export-\(UUID().uuidString).mp4")
                session.outputURL = out
                session.outputFileType = .mp4
                session.shouldOptimizeForNetworkUse = true
                await session.export()
                if session.status == .completed, FileManager.default.fileExists(atPath: out.path) {
                    uploadURL = out
                    exportedURL = out
                    let stem = (name as NSString).deletingPathExtension
                    finalName = (stem.isEmpty ? "Video" : stem) + ".mp4"
                }
            }
        }

        guard let data = try? Data(contentsOf: uploadURL), !data.isEmpty else {
            error = "Couldn't read \(name)."
            return
        }
        guard data.count <= maxUploadBytes else {
            error = "That video is too large to send (over 55 MB even after compression). Try a shorter clip."
            return
        }
        pendingImages.append(PendingImage(preview: thumb, upload: .init(name: finalName, data: data), isVideo: true, durationText: durationText))
    }

    /// Any image (photo, file, or drop), sized down to what the agents use and sent as JPEG.
    /// The name goes without an extension; the Mac adds the right one.
    private func addImage(_ data: Data, name: String) {
        guard let image = UIImage(data: data) else { return }
        let scaled = image.scaledDown(toEdge: 2576)
        guard let jpeg = scaled.jpegData(compressionQuality: 0.85) else { return }
        let base = (name as NSString).deletingPathExtension
        pendingImages.append(PendingImage(preview: scaled, upload: .init(name: base.isEmpty ? "Image" : base, data: jpeg)))
    }

    // MARK: - Message box

    /// Next Steps (a Chatterbox plugin, Settings → Plugins on the Mac): tap one to put it in
    /// the box as a draft you can edit. Nothing is sent on its own.
    private func nextStepsChips(_ steps: [String]) -> some View {
        // Folded to one line until you open it, so suggestions don't take over the screen;
        // open, one per line, in full, so each can be read before tapping.
        let expanded = expandedSteps == steps
        return VStack(alignment: .leading, spacing: 5) {
            HStack {
                Button {
                    withAnimation(.snappy(duration: 0.2)) { expandedSteps = expanded ? nil : steps }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "chevron.right").font(.caption2.weight(.semibold))
                            .rotationEffect(.degrees(expanded ? 90 : 0))
                        Text("Next steps · \(steps.count)").font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 22, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(expanded ? "Hide suggested next steps" : "Show \(steps.count) suggested next steps")
                Button { dismissedSteps = steps } label: {
                    Image(systemName: "xmark").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                        .frame(width: 28, height: 22)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss suggestions")
            }
            if expanded { ForEach(steps, id: \.self) { step in
                Button { draft = step } label: {
                    Text(step).font(.footnote)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 11).padding(.vertical, 7)
                        .background(RoundedRectangle(cornerRadius: 10).fill(Color(uiColor: .secondarySystemBackground)))
                }
                .buttonStyle(.plain)
                .accessibilityHint("Puts it in the message box to edit")
            } }
        }
        .padding(.horizontal, 4)
    }


    private var composer: some View {
        // As tall as its questions need (Shelby, 2026-12-08), up to the window less the header and
        // status line; it scrolls only past that. Measured from the window, not the transcript,
        // which shrinks as this grows (a cap from it kept shrinking and cut the card off).
        let windowHeight = (UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).first(where: \.isKeyWindow)?.bounds.height) ?? UIScreen.main.bounds.height
        let maxQuestionHeight = max(180, windowHeight - 170)
        let hasBackgroundTasks = !(detail?.backgroundTasks ?? []).isEmpty
        return VStack(alignment: .leading, spacing: 8) {
            if let detail, pendingQuestion != nil,
               detail.turnStartedAt != nil || hasBackgroundTasks || detail.contextFraction != nil {
                ChatStatusBar(detail: detail).padding(.horizontal, 4)
            } else if let detail, hasBackgroundTasks {
                ChatStatusBar(detail: detail).padding(.horizontal, 4)
            }
            if let questionItem = pendingQuestion, let questions = questionItem.questions, !questions.isEmpty {
                ScrollView {
                    QuestionsCard(item: questionItem, questions: questions) { actions.answer(questionItem.id, $0) }
                        .id(questionItem.id)
                        .background {
                            GeometryReader { geo in
                                Color.clear
                                    .onAppear { questionContentHeight = geo.size.height }
                                    .onChange(of: geo.size.height) { _, h in questionContentHeight = h }
                            }
                        }
                }
                .frame(height: questionContentHeight > 0 ? min(questionContentHeight, maxQuestionHeight) : nil)
                .frame(maxHeight: maxQuestionHeight)
                .accessibilityIdentifier("active-question-composer")
            } else {
                if !pendingImages.isEmpty || preparingVideo { pendingTray }
                if let steps = detail?.nextSteps, !steps.isEmpty, !summary.isRunning, dismissedSteps != steps { nextStepsChips(steps) }
                if draft.hasPrefix("!") {
                    Label("Runs in your shell on the Mac\(detail?.folder.map { " in " + ($0 as NSString).abbreviatingWithTildeInPath } ?? ""). The output goes to the agent with your next message.",
                          systemImage: "terminal")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if !commandMatches.isEmpty { commandMenu }
                composerRow
            }
        }
        .onChange(of: pendingQuestion?.id) { _, id in
            questionContentHeight = 0
            if id != nil { composing = false }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: 784)
        .frame(maxWidth: .infinity)
        // Line wrapping, attachments and clearing a draft all change the transcript's viewport.
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { _ in layoutRequests += 1 }
        .background(.bar, ignoresSafeAreaEdges: .bottom)
    }

    /// From the + menu. iOS may ask "Allow Paste?" first.
    private func pasteImages() {
        for image in UIPasteboard.general.images ?? [] {
            if let data = image.pngData() { addImage(data, name: "Pasted image") }
        }
    }

    /// While the draft is "/" and part of a name: matching commands and skills.
    private var commandMatches: [Companion.Command] {
        guard draft.hasPrefix("/"), !draft.contains(where: \.isWhitespace) else { return [] }
        let typed = draft.dropFirst().lowercased()
        let commands = detail?.commands ?? []
        let starts = commands.filter { $0.name.lowercased().hasPrefix(typed) }
        let contains = commands.filter { !$0.name.lowercased().hasPrefix(typed) && $0.name.lowercased().contains(typed) }
        return Array((starts + contains).prefix(6))
    }

    private var commandMenu: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(commandMatches) { command in
                Button { draft = "/\(command.name) " } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("/" + command.name).font(.callout.weight(.semibold)).lineLimit(1)
                        if let hint = command.argumentHint { Text(hint).font(.caption).foregroundStyle(.tertiary).lineLimit(1) }
                        Text(command.detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if command.id != commandMatches.last?.id { Divider() }
            }
        }
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(uiColor: .secondarySystemBackground)))
    }

    /// Images and videos waiting to be sent; tap an image to add notes, tap × to drop one.
    private var pendingTray: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(pendingImages) { pending in
                    ZStack {
                        if pending.isVideo {
                            Image(uiImage: pending.preview)
                                .resizable().aspectRatio(contentMode: .fill)
                                .frame(width: 64, height: 64)
                                .overlay {
                                    Image(systemName: "play.circle.fill")
                                        .font(.title3)
                                        .foregroundStyle(.white)
                                        .shadow(radius: 2)
                                }
                                .overlay(alignment: .bottomLeading) {
                                    if let duration = pending.durationText {
                                        Text(duration)
                                            .font(.system(size: 9, weight: .semibold).monospacedDigit())
                                            .foregroundStyle(.white)
                                            .padding(.horizontal, 4).padding(.vertical, 1)
                                            .background(Capsule().fill(.black.opacity(0.65)))
                                            .padding(4)
                                    }
                                }
                        } else {
                            Button { annotatingPending = pending } label: {
                                Image(uiImage: pending.preview)
                                    .resizable().aspectRatio(contentMode: .fill)
                                    .frame(width: 64, height: 64)
                                    .overlay(alignment: .bottomLeading) {
                                        Image(systemName: "pencil")
                                            .font(.system(size: 10, weight: .bold))
                                            .foregroundStyle(.white)
                                            .padding(4)
                                            .background(Circle().fill(.black.opacity(0.6)))
                                            .padding(4)
                                    }
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Annotate \(pending.upload.name)")
                            .accessibilityHint("Opens notes and markup for this image")
                        }
                    }
                    .frame(width: 64, height: 64)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay(alignment: .topTrailing) {
                        Button { pendingImages.removeAll { $0.id == pending.id } } label: {
                            Image(systemName: "xmark.circle.fill").symbolRenderingMode(.palette)
                                .foregroundStyle(.white, .black.opacity(0.6))
                        }
                        .accessibilityLabel("Remove \(pending.upload.name)")
                        .padding(3)
                    }
                }
                if preparingVideo {
                    RoundedRectangle(cornerRadius: 8)
                        .fill(Color(uiColor: .secondarySystemBackground))
                        .frame(width: 64, height: 64)
                        .overlay { ProgressView() }
                }
            }
        }
    }

    /// Compact status tucked into the bottom row of the stacked composer card (context ring + turn timer).
    @ViewBuilder
    private func inlineComposerStatus(_ detail: Companion.ChatDetail) -> some View {
        let hasTimer = detail.turnStartedAt != nil
        let hasContext = detail.contextFraction != nil
        if hasTimer || hasContext {
            HStack(spacing: 5) {
                if let fraction = detail.contextFraction {
                    let ringColor: Color = fraction >= 0.9 ? .red : fraction >= 0.75 ? .orange : .secondary
                    ZStack {
                        Circle().stroke(Color.secondary.opacity(0.25), lineWidth: 2)
                        Circle().trim(from: 0, to: max(0.02, fraction))
                            .stroke(ringColor, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                    }
                    .frame(width: 12, height: 12)
                    .accessibilityHidden(true)
                }
                if let started = detail.turnStartedAt {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        let elapsed = durationText(Int(context.date.timeIntervalSince(started)))
                        if let fraction = detail.contextFraction {
                            Text("Working \(elapsed) \u{00B7} \(Int((fraction * 100).rounded()))%")
                                .monospacedDigit()
                        } else {
                            Text("Working \(elapsed)")
                                .monospacedDigit()
                        }
                    }
                } else if let fraction = detail.contextFraction {
                    let pct = Int((fraction * 100).rounded())
                    Text("\(pct)%")
                        .monospacedDigit()
                        .foregroundStyle(fraction >= 0.9 ? .red : fraction >= 0.75 ? .orange : .secondary)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .minimumScaleFactor(0.85)
            .accessibilityElement(children: .combine)
        }
    }

    /// Full-width stacked composer card (Shelby, 2026-12-08): text spans 100% of the column on top,
    /// with +, inline status (working timer + context %), and send/queue buttons tucked below.
    private var composerRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            TextField(store.delayedPrompts[chat.id] != nil
                        ? "Add to pending prompt\u{2026}"
                        : summary.isRunning ? "Queue a message while it works\u{2026}" : "Message",
                      text: Binding(get: { draft }, set: { draft = $0 }), axis: .vertical)
                .accessibilityLabel("Message")
                .accessibilityIdentifier("messageComposer")
                .lineLimit(1...6)
                .focused($composing)
                .task(id: "\(store.pendingComposerFocus?.uuidString ?? "")|\(scenePhase)") {
                    guard scenePhase == .active, store.pendingComposerFocus == chat.id else { return }
                    await Task.yield()
                    guard !Task.isCancelled, store.pendingComposerFocus == chat.id else { return }
                    composing = true
                    store.pendingComposerFocus = nil
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .padding(.top, 10)

            HStack(alignment: .center, spacing: 8) {
                // The pickers open from the chat, not from inside the menu, where iOS doesn't
                // reliably show them.
                Menu {
                    Button { choosingPhotos = true } label: { Label("Photos & Videos", systemImage: "photo.on.rectangle") }
                    Button { choosingFiles = true } label: { Label("Files", systemImage: "folder") }
                    Button { pasteImages() } label: { Label("Paste Image", systemImage: "doc.on.clipboard") }
                    Button { sketch = SketchRequest(background: nil) } label: { Label("Sketch", systemImage: "pencil.tip.crop.circle") }
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 30, height: 30)
                        .background(Circle().fill(Color.primary.opacity(0.11)))
                        .frame(width: 32, height: 32)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Add a photo, video, file, or sketch")

                if let detail {
                    inlineComposerStatus(detail)
                }

                Spacer(minLength: 4)

                if defaultsToQueue {
                    Button { Task { await send(now: false, queue: true, sendNext: true, bypassQueuePrompt: true) } } label: {
                        Image(systemName: "return.right")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(canQueue ? Color.white : Color.secondary)
                            .frame(width: 30, height: 30)
                            .background(Circle().fill(canQueue ? agentAccent : Color.primary.opacity(0.11)))
                            .frame(width: 32, height: 32)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!canQueue)
                    .accessibilityLabel("Send Next")
                    .accessibilityHint("Queues this message to send right after the current reply finishes")
                    .accessibilityIdentifier("sendNextComposerMessage")

                    Button { Task { await send(queue: true, bypassQueuePrompt: true) } } label: {
                        Image(systemName: sending ? "ellipsis" : "clock.fill")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(canQueue ? Color.white : Color.secondary)
                            .frame(width: 30, height: 30)
                            .background(Circle().fill(canQueue ? ReaderStyle.bubbleColor(queuedColorID) : Color.primary.opacity(0.11)))
                            .frame(width: 32, height: 32)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!canQueue)
                    .contextMenu {
                        Button { Task { await send(now: false, queue: false, bypassQueuePrompt: true) } } label: {
                            Label("Send Instead (with timer)", systemImage: "arrow.up.circle")
                        }
                        .disabled(!canSend)
                        if summary.isRunning {
                            Button { Task { await send(now: false, queue: true, sendNext: true, bypassQueuePrompt: true) } } label: {
                                Label("Send Next (after this reply)", systemImage: "return.right")
                            }
                            .disabled(!canQueue)
                            Button { Task { await send(now: true, bypassQueuePrompt: true) } } label: {
                                Label("Send Now (stop and send)", systemImage: "bolt.fill")
                            }
                            .disabled(!canSend)
                        }
                    }
                    .accessibilityLabel("Queue")
                    .accessibilityHint("Adds this message to the queue; hold to send instead")
                    .accessibilityIdentifier("queueComposerMessage")
                } else {
                    Button { Task { await send(queue: true) } } label: {
                        Image(systemName: "clock.fill")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(canQueue ? Color.white : Color.secondary)
                            .frame(width: 30, height: 30)
                            .background(Circle().fill(canQueue ? ReaderStyle.bubbleColor(queuedColorID) : Color.primary.opacity(0.11)))
                            .frame(width: 32, height: 32)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!canQueue)
                    .contextMenu {
                        if summary.isRunning {
                            Button { Task { await send(now: false, queue: true, sendNext: true, bypassQueuePrompt: true) } } label: {
                                Label("Send Next (after this reply)", systemImage: "arrow.turn.down.right")
                            }
                            .disabled(!canQueue)
                        }
                    }
                    .accessibilityLabel("Queue")
                    .accessibilityHint("Adds this message to the queue without sending it yet")
                    .accessibilityIdentifier("queueComposerMessage")

                    // While the agent works, the send button adds to the reply; hold it to Send Now.
                    Button { Task { await send() } } label: {
                        Image(systemName: sending ? "ellipsis" : "arrow.up")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(canSend ? Color.white : Color.secondary)
                            .frame(width: 30, height: 30)
                            .background(Circle().fill(canSend ? agentAccent : Color.primary.opacity(0.11)))
                            .frame(width: 32, height: 32)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!canSend)
                    .contextMenu {
                        if summary.isRunning {
                            Button { Task { await send(now: true) } } label: {
                                Label("Send Now (stop and send)", systemImage: "bolt.fill")
                            }
                            .disabled(!canSend)
                        }
                    }
                    .accessibilityLabel("Send")
                }
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 7)
        }
        .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(Color(uiColor: .secondarySystemBackground)))
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(agentAccent.opacity(0.35), lineWidth: 1))
    }
}

private extension UIImage {
    func scaledDown(toEdge maxEdge: CGFloat) -> UIImage {
        let edge = max(size.width, size.height)
        guard edge > maxEdge else { return self }
        let ratio = maxEdge / edge
        let target = CGSize(width: size.width * ratio, height: size.height * ratio)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: target, format: format).image { _ in draw(in: CGRect(origin: .zero, size: target)) }
    }
}

/// Reports a reply-start row's top Y within the transcript content space (fires only on layout,
/// not while scrolling).
private struct ReplyStartMeasurement: ViewModifier {
    let active: Bool
    let space: String
    let report: (CGFloat) -> Void

    func body(content: Content) -> some View {
        if active, !space.isEmpty {
            content.onGeometryChange(for: CGFloat.self) {
                $0.frame(in: .named(space)).minY.rounded()
            } action: { y in
                report(y)
            }
        } else {
            content
        }
    }
}

/// Isolates transcript layout from the screen's navigation and attachment presentation.
private struct MobileTranscriptRows: View {
    let items: [Companion.Item]
    let chat: UUID
    let backend: String
    let actions: ItemActions
    var replyStartIDs: Set<UUID> = []
    var transcriptSpace: String = ""
    var onReplyStartY: (UUID, CGFloat) -> Void = { _, _ in }

    var body: some View {
        let recentCutoff = max(0, items.count - 4)
        ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
            ItemRow(item: item, chat: chat, backend: backend, actions: actions,
                    replyActions: item.kind == .assistant && ReplyActions.containsInteractiveBlock(item.text) ? replyActions(for: item.id) : nil,
                    isRecent: index >= recentCutoff)
                .modifier(ReplyStartMeasurement(
                    active: replyStartIDs.contains(item.id),
                    space: transcriptSpace
                ) { y in
                    onReplyStartY(item.id, y)
                })
                .id(item.id)
        }
    }

    /// A reply's ```actions buttons: live only while it's the newest reply, with nothing sent after it.
    private func replyActions(for id: UUID) -> ReplyActionContext? {
        guard let index = items.lastIndex(where: { $0.id == id }) else { return nil }
        let turns = items[(index + 1)...].lazy.map { item -> ReplyActions.Turn in
            switch item.kind {
            case .user: return .user(item.text)
            case .assistant: return .reply
            default: return .other
            }
        }
        return ReplyActionContext(state: ReplyActions.state(following: turns), send: actions.send, tint: MobileConversationStyle.accent(for: backend))
    }
}

private struct MobileOfflineQueueTray: View {
    let items: [OfflineQueuedMessage]
    let isFlushing: Bool
    let onRetry: () -> Void
    let onEdit: (UUID) -> Void
    let onRemove: (UUID) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "wifi.slash")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.orange)
                Text(items.count == 1
                     ? "Waiting to connect \u{00B7} will add to queue"
                     : "\(items.count) waiting to connect \u{00B7} will add to queue")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.orange)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button(action: onRetry) {
                    if isFlushing {
                        ProgressView().controlSize(.mini)
                            .frame(width: 26, height: 26)
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.orange)
                            .frame(width: 26, height: 26)
                            .background(Circle().fill(Color.orange.opacity(0.16)))
                            .contentShape(Circle())
                    }
                }
                .buttonStyle(.plain)
                .disabled(isFlushing)
                .accessibilityLabel("Retry sending to queue")
                .accessibilityIdentifier("offline-queued-retry")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)

            Divider().opacity(0.4)

            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(items.enumerated()), id: \.element.id) { idx, item in
                    HStack(alignment: .center, spacing: 8) {
                        VStack(alignment: .leading, spacing: 3) {
                            if !item.text.isEmpty {
                                Text(item.text)
                                    .font(.subheadline)
                                    .foregroundStyle(.primary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            if !item.images.isEmpty {
                                Label("\(item.images.count) attachment\(item.images.count == 1 ? "" : "s")", systemImage: "paperclip")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            if let err = item.lastError, !err.isEmpty {
                                Text(err)
                                    .font(.caption2)
                                    .foregroundStyle(.red)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)

                        Button { onEdit(item.id) } label: {
                            Image(systemName: "pencil")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .frame(width: 28, height: 28)
                                .background(Circle().fill(Color.primary.opacity(0.08)))
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Edit offline prompt")
                        .accessibilityIdentifier("offline-queued-edit")

                        Button { onRemove(item.id) } label: {
                            Image(systemName: "xmark")
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(.secondary)
                                .frame(width: 28, height: 28)
                                .background(Circle().fill(Color.primary.opacity(0.08)))
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Remove offline prompt")
                        .accessibilityIdentifier("offline-queued-remove")
                    }
                    if idx + 1 < items.count { Divider().opacity(0.35) }
                }
            }
            .padding(12)
        }
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color(uiColor: .secondarySystemBackground))
                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color.orange.opacity(0.08)))
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(Color.orange.opacity(0.45), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                )
        )
        .padding(.top, 6)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("offline-queued-tray")
    }
}

private struct MobileQueuedMessagesTray: View {
    let items: [Companion.Item]
    let isRunning: Bool
    let autoResume: Bool
    let autoResumePausedReason: String?
    let maxHeight: CGFloat
    let onToggleAutoResume: (Bool) -> Void
    let onSelectAllAutoSend: (Bool) -> Void
    let onReorder: ([UUID]) -> Void
    let onSend: (UUID) -> Void
    let onSendNext: (UUID) -> Void
    let onSendAll: () -> Void
    let onEdit: (Companion.Item) -> Void
    let onRemove: (UUID) -> Void
    let onClearAll: () -> Void

    @AppStorage(MobileAppearance.queuedKey, store: AppPreferences.defaults) private var queuedColorID = ReaderStyle.queuedDefault
    @State private var expanded = false
    @State private var confirmingClearAll = false
    @State private var actionOverlayItemID: UUID?
    @State private var headerHeight: CGFloat = 88
    @State private var contentHeight: CGFloat = 0
    @State private var draggingID: UUID?

    private var accent: Color { ReaderStyle.bubbleColor(queuedColorID) }
    private var sendLabel: String { isRunning ? "Send Now" : "Send" }
    private var armedItem: Companion.Item? { items.first { $0.sendNext == true } }
    private var selectedCount: Int { items.filter { $0.sendNext == true }.count }
    private var allSelected: Bool { !items.isEmpty && selectedCount == items.count }
    private var isPaused: Bool { autoResume && autoResumePausedReason != nil }
    private var isSingle: Bool { items.count == 1 }
    private var maxBodyHeight: CGFloat { max(72, maxHeight - (isSingle ? 0 : headerHeight) - 2) }

    var body: some View {
        VStack(alignment: .trailing, spacing: 8) {
            collapsibleCard
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.top, 6)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("queued-messages-tray")
        .onChange(of: expanded) { _, isExpanded in
            if !isExpanded { actionOverlayItemID = nil }
        }
        .onChange(of: items.map(\.id)) { _, ids in
            if let active = actionOverlayItemID, !ids.contains(active) {
                actionOverlayItemID = nil
            }
        }
        .confirmationDialog(
            "Clear all \(items.count) queued messages?",
            isPresented: $confirmingClearAll,
            titleVisibility: .visible
        ) {
            Button("Clear All", role: .destructive) { onClearAll() }
            Button("Cancel", role: .cancel) {}
        }
    }

    private func moveItem(at index: Int, by delta: Int) {
        let target = index + delta
        guard target >= 0, target < items.count else { return }
        var ids = items.map(\.id)
        let moved = ids.remove(at: index)
        ids.insert(moved, at: target)
        withAnimation(.snappy(duration: 0.18)) {
            onReorder(ids)
        }
    }

    private var autoResumeToggleButton: some View {
        MobileQueuedActionIconButton(
            systemImage: isPaused ? "pause.fill" : "repeat",
            glyphSize: 13,
            buttonSize: 28,
            hitSize: 32,
            label: autoResume ? (isPaused ? "Auto-resume paused" : "Auto-resume on") : "Auto-resume off",
            hint: autoResume
                ? "Auto-sends selected queued prompts after each turn; tap to turn off"
                : "Turn on Auto-resume for queued prompts",
            style: autoResume ? .filled(isPaused ? Color.orange : accent) : .neutral(emphasized: true),
            identifier: "queued-auto-resume-toggle"
        ) {
            let next = !autoResume
            onToggleAutoResume(next)
            if next && items.count > 1 && !expanded {
                withAnimation(.snappy(duration: 0.2)) { expanded = true }
            }
        }
    }

    private var sendAllIconButton: some View {
        MobileQueuedDoubleArrowIconButton(
            buttonSize: 28,
            hitSize: 32,
            label: isRunning ? "Send All Now" : "Send All",
            hint: isRunning ? "Stops the current turn and sends all queued messages together" : "Sends all queued messages together",
            style: expanded && !autoResume ? .filled(accent) : .neutral(emphasized: true),
            identifier: "queued-send-all",
            action: onSendAll
        )
    }

    @ViewBuilder
    private func moreButton(for item: Companion.Item) -> some View {
        let isOpen = actionOverlayItemID == item.id
        MobileQueuedActionIconButton(
            systemImage: "ellipsis",
            glyphSize: 13,
            buttonSize: 28,
            hitSize: 32,
            label: isOpen ? "Hide prompt actions" : "Prompt actions",
            hint: "Shows reorder, send, edit, and delete options",
            style: isOpen ? .filled(accent) : .neutral(emphasized: true),
            identifier: "queued-item-more"
        ) {
            withAnimation(.snappy(duration: 0.18)) {
                actionOverlayItemID = isOpen ? nil : item.id
            }
        }
    }

    @ViewBuilder
    private func rowActionOverlay(for item: Companion.Item, index: Int?) -> some View {
        let isNext = isRunning && item.sendNext == true
        ZStack {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color(uiColor: .secondarySystemBackground).opacity(0.95))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(accent.opacity(0.08))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(accent.opacity(0.35), lineWidth: 1)
                )
                .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .onTapGesture {
                    withAnimation(.snappy(duration: 0.16)) { actionOverlayItemID = nil }
                }

            HStack(spacing: 6) {
                if let index, items.count > 1 {
                    MobileQueuedActionIconButton(
                        systemImage: "chevron.up",
                        glyphSize: 12,
                        buttonSize: 28,
                        hitSize: 30,
                        label: "Move up",
                        hint: "Moves this prompt earlier in the queue",
                        style: .neutral(emphasized: index > 0),
                        identifier: "queued-move-up"
                    ) {
                        moveItem(at: index, by: -1)
                    }
                    .opacity(index == 0 ? 0.35 : 1)
                    .disabled(index == 0)

                    MobileQueuedActionIconButton(
                        systemImage: "chevron.down",
                        glyphSize: 12,
                        buttonSize: 28,
                        hitSize: 30,
                        label: "Move down",
                        hint: "Moves this prompt later in the queue",
                        style: .neutral(emphasized: index + 1 < items.count),
                        identifier: "queued-move-down"
                    ) {
                        moveItem(at: index, by: 1)
                    }
                    .opacity(index + 1 >= items.count ? 0.35 : 1)
                    .disabled(index + 1 >= items.count)

                    Rectangle()
                        .fill(Color.primary.opacity(0.14))
                        .frame(width: 1, height: 18)
                        .padding(.horizontal, 2)
                }

                if isRunning && !autoResume {
                    MobileQueuedActionIconButton(
                        systemImage: "return.right",
                        glyphSize: 13,
                        buttonSize: 28,
                        hitSize: 30,
                        label: isNext ? "Sending Next" : "Send Next",
                        hint: isNext
                            ? "Auto-sends after this turn finishes; tap to cancel"
                            : "Auto-sends right after the current turn finishes",
                        // Off: white like the other buttons (Shelby, 2026-12-08); on: the queued color.
                        style: isNext ? .filled(accent) : .neutral(emphasized: true),
                        identifier: "queued-send-next"
                    ) {
                        actionOverlayItemID = nil
                        onSendNext(item.id)
                    }
                }

                MobileQueuedActionIconButton(
                    systemImage: "arrow.up",
                    glyphSize: 13,
                    buttonSize: 28,
                    hitSize: 30,
                    label: sendLabel,
                    hint: isRunning ? "Stops the current turn and sends immediately" : "Sends the queued message",
                    style: isRunning ? .neutral(emphasized: true) : .filled(accent),
                    identifier: "queued-send-now"
                ) {
                    actionOverlayItemID = nil
                    onSend(item.id)
                }

                MobileQueuedActionIconButton(
                    systemImage: "pencil",
                    glyphSize: 13,
                    buttonSize: 28,
                    hitSize: 30,
                    label: "Edit",
                    hint: "Moves the message back into the message box",
                    style: .neutral(emphasized: false),
                    identifier: "queued-edit"
                ) {
                    actionOverlayItemID = nil
                    onEdit(item)
                }

                MobileQueuedActionIconButton(
                    systemImage: "trash",
                    glyphSize: 12,
                    buttonSize: 28,
                    hitSize: 30,
                    label: "Remove queued message",
                    hint: "Removes this message from the queue",
                    style: .destructive,
                    identifier: "queued-remove"
                ) {
                    actionOverlayItemID = nil
                    onRemove(item.id)
                }

                Spacer(minLength: 2)

                MobileQueuedActionIconButton(
                    systemImage: "xmark",
                    glyphSize: 12,
                    buttonSize: 28,
                    hitSize: 30,
                    label: "Close options",
                    hint: "Hides prompt actions",
                    style: .neutral(emphasized: false),
                    identifier: "queued-overlay-close"
                ) {
                    withAnimation(.snappy(duration: 0.16)) { actionOverlayItemID = nil }
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
        }
        .shadow(color: .black.opacity(0.28), radius: 8, y: 2)
        .transition(.opacity.combined(with: .scale(scale: 0.97)))
    }

    private var collapsibleCard: some View {
        let isNextArmed = (isRunning || autoResume) && armedItem != nil
        let singleItem = isSingle ? items.first : nil
        let headerTitle: String = {
            if isPaused { return "Paused" }
            if autoResume { return "\(selectedCount)/\(items.count) queued" }
            return "\(items.count) queued"
        }()
        return VStack(alignment: .leading, spacing: 0) {
            if let singleItem {
                // One queued prompt: show it directly with no "1 queued" header (Shelby, 2026-12-08).
                ScrollView {
                    expandedBody(singleItem: singleItem)
                        .background {
                            GeometryReader { geo in
                                Color.clear
                                    .onAppear { contentHeight = geo.size.height }
                                    .onChange(of: geo.size.height) { _, h in contentHeight = h }
                            }
                        }
                }
                .frame(height: contentHeight > 0 ? min(contentHeight, maxBodyHeight) : min(60, maxBodyHeight))
            } else {
                // Header bar for 2+ queued prompts: Auto-resume far left, count, Send All + chevron on right;
                // tapping anywhere on the header bar toggles expand/collapse (Shelby, 2026-12-08).
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 8) {
                        autoResumeToggleButton

                        Text(headerTitle)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(isPaused ? Color.orange : (autoResume ? accent : .primary))
                            .lineLimit(1)
                            .allowsHitTesting(false)

                        Spacer(minLength: 4)

                        sendAllIconButton

                        Image(systemName: expanded ? "chevron.up" : "chevron.down")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 22, height: 28)
                            .allowsHitTesting(false)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)

                    if !expanded, let reason = autoResumePausedReason, autoResume {
                        Text(reason)
                            .font(.caption)
                            .foregroundStyle(Color.orange)
                            .lineLimit(1)
                            .padding(.horizontal, 12)
                            .padding(.bottom, 8)
                            .allowsHitTesting(false)
                    }
                }
                .background {
                    Button {
                        withAnimation(.snappy(duration: 0.2)) { expanded.toggle() }
                    } label: {
                        Color.clear.contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(expanded ? "Minimize queued messages" : "Expand queued messages")
                    .accessibilityIdentifier("queued-toggle")
                    // Clearing them all: long-press the header, out of the header's buttons.
                    .contextMenu {
                        Button("Clear All \(items.count) Queued", systemImage: "trash", role: .destructive) {
                            confirmingClearAll = true
                        }
                    }
                }
                .background {
                    GeometryReader { geo in
                        Color.clear
                            .onAppear { headerHeight = geo.size.height }
                            .onChange(of: geo.size.height) { _, h in headerHeight = h }
                    }
                }

                if expanded {
                    Divider().opacity(0.5)
                    ScrollView {
                        expandedBody(singleItem: nil)
                            .background {
                                GeometryReader { geo in
                                    Color.clear
                                        .onAppear { contentHeight = geo.size.height }
                                        .onChange(of: geo.size.height) { _, h in contentHeight = h }
                                }
                            }
                    }
                    .frame(height: contentHeight > 0 ? min(contentHeight, maxBodyHeight) : min(60, maxBodyHeight))
                }
            }
        }
        .background(
            ZStack {
                if !expanded && !isSingle {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(accent.opacity(0.06))
                        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(accent.opacity(0.24), lineWidth: 1))
                        .padding(.horizontal, 6)
                        .offset(y: 4)
                }
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color(uiColor: .secondarySystemBackground))
                    .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).fill((isPaused ? Color.orange : accent).opacity((isSingle && isNextArmed) || autoResume ? 0.14 : 0.08)))
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(
                                (isPaused ? Color.orange : accent).opacity((isSingle && isNextArmed) || autoResume ? 0.6 : 0.35),
                                style: (isSingle && !isNextArmed && !autoResume)
                                    ? StrokeStyle(lineWidth: 1, dash: [4, 3])
                                    : StrokeStyle(lineWidth: (isSingle && isNextArmed) || autoResume ? 1.25 : 1)
                            )
                    )
            }
        )
        .padding(.bottom, (expanded || isSingle) ? 0 : 4)
    }

    @ViewBuilder
    private func expandedBody(singleItem: Companion.Item?) -> some View {
        if let singleItem {
            VStack(alignment: .leading, spacing: 8) {
                if autoResume {
                    autoResumeSubbar(singleItem: singleItem)
                }
                HStack(alignment: .center, spacing: 8) {
                    VStack(alignment: .leading, spacing: 8) {
                        if !singleItem.text.isEmpty {
                            Text(singleItem.text)
                                .font(.subheadline)
                                .foregroundStyle(autoResume && singleItem.sendNext != true ? .secondary : .primary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if !singleItem.attachments.isEmpty {
                            Label("\(singleItem.attachments.count) attachment\(singleItem.attachments.count == 1 ? "" : "s")", systemImage: "paperclip")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    moreButton(for: singleItem)
                }
                .frame(minHeight: 38)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .overlay {
                if actionOverlayItemID == singleItem.id {
                    rowActionOverlay(for: singleItem, index: nil)
                        .padding(8)
                }
            }
        } else {
            VStack(alignment: .leading, spacing: 8) {
                if autoResume {
                    autoResumeSubbar(singleItem: nil)
                    Divider().opacity(0.35)
                }
                ForEach(Array(items.enumerated()), id: \.element.id) { idx, item in
                    let isSelected = item.sendNext == true
                    let isNext = isRunning && isSelected
                    HStack(alignment: .center, spacing: 8) {
                        rowLeadingBadge(idx: idx, item: item, isSelected: isSelected, isNext: isNext)
                        rowTextBody(item: item, isSelected: isSelected)
                        moreButton(for: item)
                    }
                    .frame(minHeight: 38)
                    .padding(.vertical, 2)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(draggingID == item.id ? accent.opacity(0.10) : Color.clear)
                    )
                    .overlay {
                        if actionOverlayItemID == item.id {
                            rowActionOverlay(for: item, index: idx)
                        }
                    }
                    .onDrag {
                        draggingID = item.id
                        return NSItemProvider(object: item.id.uuidString as NSString)
                    }
                    .onDrop(of: [.plainText], delegate: MobileQueuedReorderDropDelegate(
                        targetID: item.id,
                        itemIDs: items.map(\.id),
                        draggingID: $draggingID,
                        onReorder: onReorder
                    ))
                    if idx + 1 < items.count { Divider().opacity(0.35) }
                }
            }
            .padding(12)
        }
    }

    @ViewBuilder
    private func rowLeadingBadge(idx: Int, item: Companion.Item, isSelected: Bool, isNext: Bool) -> some View {
        if autoResume {
            Button { onSendNext(item.id) } label: {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(isSelected ? accent : .secondary)
                    .frame(width: 22, height: 22)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isSelected ? "Selected for Auto-resume" : "Not selected for Auto-resume")
            .accessibilityIdentifier("queued-auto-checkbox")
        } else {
            Text("\(idx + 1)")
                .font(.caption2.weight(.bold).monospacedDigit())
                .foregroundStyle(isNext ? .white : .secondary)
                .frame(width: 18, height: 18)
                .background(Circle().fill(isNext ? accent : Color.primary.opacity(0.10)))
        }
    }

    private func rowTextBody(item: Companion.Item, isSelected: Bool) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            if !item.text.isEmpty {
                Text(item.text)
                    .font(.subheadline)
                    .foregroundStyle(autoResume && !isSelected ? .secondary : .primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !item.attachments.isEmpty {
                Label("\(item.attachments.count) attachment\(item.attachments.count == 1 ? "" : "s")", systemImage: "paperclip")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func autoResumeSubbar(singleItem: Companion.Item?) -> some View {
        HStack(spacing: 8) {
            if let reason = autoResumePausedReason {
                Label("\(reason) — reply to continue", systemImage: "pause.circle.fill")
                    .font(.caption)
                    .foregroundStyle(Color.orange)
            } else if let singleItem {
                Button { onSendNext(singleItem.id) } label: {
                    HStack(spacing: 6) {
                        Image(systemName: singleItem.sendNext == true ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(singleItem.sendNext == true ? accent : .secondary)
                        Text(singleItem.sendNext == true
                             ? "Auto-sends after turn (unless reply needs you)"
                             : "Skipped — tap to include")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("queued-auto-checkbox")
            } else {
                Text("Checked prompts run in order · pauses if needed")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            if singleItem != nil {
                Button("Off") { onToggleAutoResume(false) }
                    .buttonStyle(.plain)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(accent)
            } else {
                if !isRunning, let firstSelected = armedItem {
                    Button { onSend(firstSelected.id) } label: {
                        Text("Start")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(accent, in: Capsule())
                            .foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)
                }
                Button(allSelected ? "None" : "All") {
                    onSelectAllAutoSend(!allSelected)
                }
                .buttonStyle(.plain)
                .font(.caption.weight(.semibold))
                .foregroundStyle(accent)
                .accessibilityIdentifier("queued-auto-select-all")
            }
        }
    }

    private func previewText(for item: Companion.Item) -> String {
        let trimmed = item.text.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\n", with: " ")
        if !trimmed.isEmpty { return trimmed }
        if !item.attachments.isEmpty { return "\(item.attachments.count) attachment\(item.attachments.count == 1 ? "" : "s")" }
        return "Queued message"
    }
}

private struct MobileQueuedReorderDropDelegate: DropDelegate {
    let targetID: UUID
    let itemIDs: [UUID]
    @Binding var draggingID: UUID?
    let onReorder: ([UUID]) -> Void

    func validateDrop(info: DropInfo) -> Bool { draggingID != nil }

    func dropEntered(info: DropInfo) {
        guard let dragged = draggingID, dragged != targetID,
              let from = itemIDs.firstIndex(of: dragged),
              let to = itemIDs.firstIndex(of: targetID) else { return }
        var updated = itemIDs
        let moved = updated.remove(at: from)
        updated.insert(moved, at: to)
        withAnimation(.snappy(duration: 0.18)) {
            onReorder(updated)
        }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: draggingID != nil ? .move : .cancel)
    }

    func performDrop(info: DropInfo) -> Bool {
        let handled = draggingID != nil
        draggingID = nil
        return handled
    }
}

private struct MobileQueuedDoubleArrowIconButton: View {
    var buttonSize: CGFloat = 32
    var hitSize: CGFloat = 36
    let label: String
    let hint: String
    let style: MobileQueuedActionIconButton.Style
    let identifier: String
    let action: () -> Void

    private var iconColor: Color {
        switch style {
        case .filled: return .white
        case .tinted(let accent): return accent
        case .neutral(let emphasized): return emphasized ? .primary : .secondary
        case .destructive: return .red
        }
    }

    private var fillColor: Color {
        switch style {
        case .filled(let accent): return accent
        case .tinted(let accent): return accent.opacity(0.18)
        case .neutral(let emphasized): return Color.primary.opacity(emphasized ? 0.14 : 0.09)
        case .destructive: return Color.red.opacity(0.16)
        }
    }

    private var borderColor: Color {
        switch style {
        case .filled(let accent): return accent.opacity(0.25)
        case .tinted(let accent): return accent.opacity(0.38)
        case .neutral: return Color.primary.opacity(0.15)
        case .destructive: return Color.red.opacity(0.32)
        }
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: -3.5) {
                Image(systemName: "arrow.up")
                Image(systemName: "arrow.up")
            }
            .font(.system(size: buttonSize <= 28 ? 11.5 : 13, weight: .semibold))
            .foregroundStyle(iconColor)
            .frame(width: buttonSize, height: buttonSize)
            .background(Circle().fill(fillColor))
            .overlay(Circle().strokeBorder(borderColor, lineWidth: 1))
            .frame(width: hitSize, height: hitSize)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityHint(hint)
        .accessibilityIdentifier(identifier)
    }
}

private struct MobileQueuedActionIconButton: View {
    enum Style {
        case filled(Color)
        case tinted(Color)
        case neutral(emphasized: Bool)
        case destructive
    }

    let systemImage: String
    var glyphSize: CGFloat = 14
    var buttonSize: CGFloat = 32
    var hitSize: CGFloat = 36
    let label: String
    let hint: String
    let style: Style
    let identifier: String
    let action: () -> Void

    private var iconColor: Color {
        switch style {
        case .filled:
            return .white
        case .tinted(let accent):
            return accent
        case .neutral(let emphasized):
            return emphasized ? .primary : .secondary
        case .destructive:
            return .red
        }
    }

    private var fillColor: Color {
        switch style {
        case .filled(let accent):
            return accent
        case .tinted(let accent):
            return accent.opacity(0.18)
        case .neutral(let emphasized):
            return Color.primary.opacity(emphasized ? 0.14 : 0.09)
        case .destructive:
            return Color.red.opacity(0.16)
        }
    }

    private var borderColor: Color {
        switch style {
        case .filled(let accent):
            return accent.opacity(0.25)
        case .tinted(let accent):
            return accent.opacity(0.38)
        case .neutral:
            return Color.primary.opacity(0.15)
        case .destructive:
            return Color.red.opacity(0.32)
        }
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: glyphSize, weight: .semibold))
                .foregroundStyle(iconColor)
                .frame(width: buttonSize, height: buttonSize)
                .background(Circle().fill(fillColor))
                .overlay(Circle().strokeBorder(borderColor, lineWidth: 1))
                .frame(width: hitSize, height: hitSize)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityHint(hint)
        .accessibilityIdentifier(identifier)
    }
}

private struct MobileDelayedPromptRow: View {
    let prompt: MobileStore.MobileDelayedPrompt
    let backend: String
    let onRecall: () -> Void
    let onSendNow: () -> Void
    @AppStorage(SendDelayPreference.styleKey) private var styleRaw = SendDelayPreference.defaultStyle.rawValue

    private var delayStyle: SendDelayStyle { SendDelayPreference.style(for: styleRaw) }

    var body: some View {
        let bubbleColor = MobileConversationStyle.bubble(for: backend)
        TimelineView(.animation) { context in
            let progress = SendDelayPreference.progress(from: prompt.startedAt, to: prompt.fireAt, now: context.date)
            let remaining = SendDelayPreference.remainingSeconds(until: prompt.fireAt, now: context.date)
            VStack(alignment: .trailing, spacing: 4) {
                HStack(alignment: .center, spacing: 4) {
                    VStack(alignment: .trailing, spacing: 6) {
                        if !prompt.text.isEmpty {
                            DelayedPromptBubble(
                                style: delayStyle,
                                progress: progress,
                                bubbleColor: bubbleColor,
                                fillOpacity: 1.0,
                                cornerRadius: 20,
                                solidBubble: true,
                                animationTime: max(0, context.date.timeIntervalSince(prompt.startedAt))
                            ) {
                                Text(prompt.text)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 9)
                                    .foregroundStyle(.white)
                            }
                        }
                        if !prompt.images.isEmpty {
                            HStack(spacing: 6) {
                                ForEach(prompt.images) { pending in
                                    Image(uiImage: pending.preview)
                                        .resizable().aspectRatio(contentMode: .fill)
                                        .frame(width: 56, height: 56)
                                        .clipShape(RoundedRectangle(cornerRadius: 8))
                                }
                            }
                            .delayedAttachmentsStyle(delayStyle, progress: progress)
                        }
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { onRecall() }

                    HStack(spacing: 2) {
                        Button(action: onRecall) {
                            Image(systemName: "arrow.uturn.backward")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(.primary)
                                .frame(width: 30, height: 30)
                                .background(Circle().fill(Color.primary.opacity(0.10)))
                                .overlay(Circle().strokeBorder(Color.primary.opacity(0.16), lineWidth: 1))
                                .frame(width: 36, height: 36)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Recall & Edit")
                        .accessibilityHint("Pulls the message back into the message box to edit")
                        .accessibilityIdentifier("delayed-recall")

                        Button(action: onSendNow) {
                            Image(systemName: "arrow.up")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundStyle(.white)
                                .frame(width: 30, height: 30)
                                .background(Circle().fill(bubbleColor))
                                .frame(width: 36, height: 36)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Send Now")
                        .accessibilityHint("Sends the message immediately")
                        .accessibilityIdentifier("delayed-send-now")
                    }
                }

                Label("Sending in \(remaining)s", systemImage: "clock")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.leading, 16)
    }
}

/// One row of the transcript, styled like the Mac's.
private struct ItemRow: View {
    @Environment(\.horizontalSizeClass) private var sizeClass
    let item: Companion.Item
    let chat: UUID
    let backend: String
    let actions: ItemActions
    var replyActions: ReplyActionContext? = nil
    /// True for the newest few rows at the bottom of the chat so their images never stall on a
    /// missed SwiftUI visibility callback.
    var isRecent: Bool = false

    var body: some View {
        switch item.kind {
        case .user:
            VStack(alignment: .trailing, spacing: 6) {
                if !item.text.isEmpty {
                    Text(item.text)
                        .textSelection(.enabled)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .foregroundStyle(.white)
                        .background(RoundedRectangle(cornerRadius: 20).fill(MobileConversationStyle.bubble(for: backend)))
                }
                images
                if item.isQueued {
                    HStack(spacing: 8) {
                        Text("Queued").font(.caption2).foregroundStyle(.secondary)
                        Button("Send Now") { actions.sendQueuedNow(item.id) }
                            .font(.caption2.weight(.semibold))
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.leading, 40)

        case .assistant:
            if item.isCommentary {
                MarkdownText(text: item.text).font(.callout).foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    MarkdownText(text: item.text, isStreaming: item.isStreaming)
                        .environment(\.replyActions, replyActions)
                        .environment(\.onEditDraft, (!item.isStreaming ? actions.editItem : nil).map { edit in
                            { draftIndex, newDraft in
                                if let updated = DraftCard.replacingDraft(at: draftIndex, in: item.text, with: newDraft) {
                                    edit(item.id, updated)
                                }
                            }
                        })
                    // Animations the reply points to, playing.
                    ForEach(item.attachments.filter { !$0.isImage && RemoteMedia.isMedia($0) }) { file in
                        RemoteMedia(file: file, chat: chat)
                    }
                    // Screenshots and renders it points to, to view and save.
                    images
                    HStack(spacing: 14) {
                        if let seconds = item.workedSeconds {
                            Label("Worked for \(durationText(seconds))", systemImage: "clock")
                        }
                        // Selecting stops at each paragraph; this copies the whole reply.
                        Button { UIPasteboard.general.string = item.text } label: { Label("Copy", systemImage: "doc.on.doc") }
                            .buttonStyle(.borderless)
                    }
                    .font(.caption).foregroundStyle(.secondary)
                }
            }

        case .thought:
            if !item.text.isEmpty { ThoughtRow(text: item.text) }

        case .tool:
            ToolRow(item: item)

        case .plan:
            if let steps = item.planSteps, !steps.isEmpty { PlanCard(steps: steps) }

        case .shell:
            ShellRow(item: item)

        case .image:
            VStack(alignment: .leading, spacing: 6) {
                images
                ForEach(item.attachments.filter(RemotePreview.isPreviewable)) { file in
                    RemotePreview(file: file, chat: chat)
                }
                ForEach(item.attachments.filter { !$0.isImage && RemoteMedia.isMedia($0) }) { file in
                    RemoteMedia(file: file, chat: chat)
                }
                if !item.text.isEmpty { Text(item.text).font(.caption).foregroundStyle(.secondary) }
            }

        case .approval:
            if let approval = item.approval {
                ApprovalCard(item: item, approval: approval, context: actions.context) { actions.decide(item.id, $0) }
            }

        case .questions:
            if let questions = item.questions, !questions.isEmpty {
                QuestionsCard(item: item, questions: questions) { actions.answer(item.id, $0) }
            }

        case .notice:
            Text(item.text)
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
        }
    }

    @ViewBuilder
    private var images: some View {
        ForEach(item.attachments.filter { $0.mediaType == "application/pdf" || ($0.name as NSString).pathExtension.lowercased() == "pdf" }) { file in
            MobilePDFButton(file: file, chat: chat)
        }
        let imageFiles = item.attachments.filter(\.isImage)
        let gifs = imageFiles.filter { ($0.name as NSString).pathExtension.lowercased() == "gif" }
        let stills = imageFiles.filter { ($0.name as NSString).pathExtension.lowercased() != "gif" }
        // A GIF plays; other images are pictures to view and mark up (in a multi-column grid when 2+).
        ForEach(gifs) { file in
            RemoteMedia(file: file, chat: chat)
        }
        if stills.count == 1, let file = stills.first {
            RemoteImage(file: file, chat: chat, isRecent: isRecent, onMarkUp: actions.markUp)
        } else if stills.count > 1 {
            let cols = (sizeClass == .regular && stills.count != 2 && stills.count != 4) ? 3 : 2
            let rowCount = (stills.count + cols - 1) / cols
            // Static VStack/HStack rows (at most 8 stills per reply): avoids SwiftUI's nested
            // LazyVGrid-in-VStack geometry bug that dropped visibility callbacks on iOS 27 Duo.
            VStack(alignment: item.kind == .user ? .trailing : .leading, spacing: 8) {
                ForEach(0..<rowCount, id: \.self) { row in
                    HStack(alignment: .top, spacing: 8) {
                        ForEach(0..<cols, id: \.self) { col in
                            let index = row * cols + col
                            if index < stills.count {
                                let file = stills[index]
                                RemoteImage(file: file, chat: chat, series: stills, seriesIndex: index, inGrid: true, isRecent: isRecent, onMarkUp: actions.markUp)
                                    .frame(maxWidth: .infinity, alignment: .top)
                            } else {
                                Color.clear.frame(maxWidth: .infinity)
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: item.kind == .user ? .trailing : .leading)
        }
        // Videos you sent from the Mac.
        if item.kind == .user {
            ForEach(item.attachments.filter { !$0.isImage && RemoteMedia.isMedia($0) }) { file in
                RemoteMedia(file: file, chat: chat)
            }
        }
    }
}

/// Visibility rather than lazy-row creation controls image downloads.
private struct ImageVisibility: ViewModifier {
    let report: (Bool) -> Void

    func body(content: Content) -> some View {
        #if DEBUG
        // Reproduce a missed viewport callback while exercising the real Download button.
        if ProcessInfo.processInfo.environment["CHATTERBOX_TEST_IMAGE_VISIBILITY"] == "missing" {
            content
        } else {
            tracked(content)
        }
        #else
        tracked(content)
        #endif
    }

    @ViewBuilder private func tracked(_ content: Content) -> some View {
        // The row's own position against the transcript's visible area: reported from the first
        // layout on, so an image already on screen when a chat opens (scrolled to the bottom)
        // loads without leaving and coming back. onScrollVisibilityChange alone missed that on
        // the Duo (iOS 27 beta); it stays as a second signal where it works.
        let measured = content.onGeometryChange(for: Bool?.self) { proxy in
            // Ignore empty zero-size layout passes so they never falsely mark a visible cell offscreen.
            guard proxy.size.width > 1, proxy.size.height > 1 else { return nil }
            guard let visible = proxy.bounds(of: .scrollView) else { return true }
            return visible.intersects(CGRect(origin: .zero, size: proxy.size))
        } action: { now in
            if let now { report(now) }
        }
        // Not "disappeared means off screen": coming back to a chat, iOS showed and removed
        // its rows in the same instant (Duo log, 2026-11-19), the picture was marked off screen
        // while it sat in view, and with its position unchanged nothing marked it back. Scrolled
        // away is the position check's to say; a row iOS really removes takes its load with it.
        if #available(iOS 18, *) {
            measured.onScrollVisibilityChange(threshold: 0.01) { if $0 { report(true) } }
        } else {
            measured
        }
    }
}

/// An image from the chat, fetched from the Mac at the size it shows here (and kept on this
/// phone); viewing, marking up or copying it gets the original. Hold it for those.
private struct RemoteImage: View {
    let file: Companion.File
    let chat: UUID
    var series: [Companion.File] = []
    var seriesIndex: Int = 0
    var inGrid = false
    var isRecent = false
    let onMarkUp: (UIImage) -> Void
    @Environment(MobileStore.self) private var store
    @Environment(\.scenePhase) private var scenePhase
    /// iOS's own word on whether the app is in front (not scenePhase: see MobileAppState).
    private var app: MobileAppState { .shared }
    @State private var image: UIImage?
    @State private var original: UIImage?
    @State private var aspect: CGFloat?
    @State private var releaseTask: Task<Void, Never>?
    @State private var viewing = false
    @State private var commenting: MobileReviewRequest?
    @State private var failed = false
    @State private var visible = false
    /// Becomes true once ImageVisibility delivers a concrete measurement; prevents recent rows
    /// from stalling on a missed initial callback while still cancelling if scrolled offscreen.
    @State private var visibilityObserved = false
    @State private var retry = 0
    /// A download is under way, and how far it's got (bytes; `expected` 0 when not known yet).
    @State private var loading = false
    @State private var received: Int64 = 0
    @State private var expected: Int64 = 0
    @State private var activeLoad: UUID?
    /// A tapped download: requested until it finishes or fails. It runs as its own task
    /// (`manual`), which no viewport callback, refresh or row "disappearing" can cancel; only
    /// the app going to the background pauses it, and coming back restarts it.
    @State private var requested = false
    @State private var manual: Task<Void, Never>?
    /// A tapped download just failed: the automatic load doesn't try again right behind it.
    @State private var skipAutomatic = false
    @State private var loadedKey: String?
    private struct LoadRequest: Hashable {
        let key: String
        let eligible: Bool
        let retry: Int
        /// The address the phone uses now: when another request finds a better one (the
        /// home address is dead away from home), a load still waiting on the old one restarts.
        let host: String?
    }
    /// 320 points wide on a 3x screen for single inline images; 540px for 2-column grid cards.
    static let displayPixels = MobileSharedMedia.singleDisplayPixels
    static let gridDisplayPixels = MobileSharedMedia.gridDisplayPixels

    private var targetDisplayPixels: Int { inGrid ? Self.gridDisplayPixels : Self.displayPixels }

    /// Exact aspect ratio from Mac-supplied metadata (available before a single byte downloads) or decoded image.
    private var resolvedAspect: CGFloat? {
        if let aspect { return aspect }
        if let w = file.width, let h = file.height, w > 0, h > 0 { return CGFloat(w) / CGFloat(h) }
        return nil
    }

    /// The original, fetched the first time it's needed; the shown copy until then.
    private func full() async -> UIImage? {
        if let original { return original }
        original = try? await store.image(file, in: chat, maxPixels: nil)
        return original ?? image
    }

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .interpolation(image.prefersNearestNeighborScaling ? .none : .medium)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(maxWidth: inGrid ? .infinity : nil, maxHeight: inGrid ? 240 : nil)
                    .accessibilityLabel(file.name)
                    .accessibilityIdentifier("chat-image-\(file.id.uuidString.lowercased())")
                    .onTapGesture { viewing = true }
            } else {
                Group {
                    if let resolvedAspect {
                        RoundedRectangle(cornerRadius: 10).fill(Color(uiColor: .secondarySystemBackground))
                            .aspectRatio(resolvedAspect, contentMode: .fit)
                    } else {
                        RoundedRectangle(cornerRadius: 10).fill(Color(uiColor: .secondarySystemBackground))
                            .frame(height: inGrid ? 120 : 160)
                    }
                }
                .overlay {
                        if failed {
                            Button("Couldn't load \(file.name). Tap to retry.") { tapped("retry") }
                                .font(.caption).foregroundStyle(.secondary).padding(8)
                                .accessibilityIdentifier("retry-image-\(file.id.uuidString.lowercased())")
                        } else if loading {
                            // How far the download has got: a bar, the percent and the data.
                            VStack(spacing: 6) {
                                if expected > 0 {
                                    ProgressView(value: Double(min(received, expected)), total: Double(expected)).frame(maxWidth: 180)
                                } else {
                                    ProgressView()
                                }
                                Text(progressText).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                    .accessibilityIdentifier("image-progress-\(file.id.uuidString.lowercased())")
                                Button("Restart Download") { tapped("restart") }
                                    .font(.caption)
                                    .accessibilityIdentifier("restart-image-\(file.id.uuidString.lowercased())")
                            }
                            .padding(8)
                        } else if loadsAutomatically {
                            // Already eligible and starting automatically: never flash a manual Download pill.
                            ProgressView()
                        } else {
                            // Fallback only when automatic loading is genuinely paused/unavailable.
                            Button { tapped("download") } label: {
                                Label("Download \(file.name)", systemImage: "arrow.down.circle").font(.caption).lineLimit(2)
                            }
                            .buttonStyle(.bordered)
                            .padding(8)
                            .accessibilityIdentifier("download-image-\(file.id.uuidString.lowercased())")
                        }
                    }
            }
        }
        .frame(maxWidth: inGrid ? .infinity : 320)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .fullScreenCover(isPresented: $viewing) {
            if let shown = original ?? image {
                let items: [MobileReviewSeriesItem]? = series.count > 1 ? series.map { entry in
                    let cachedDisplay = MobileImageCache.shared.memoryImage(MobileImageCache.key(chat: chat, file: entry, size: String(targetDisplayPixels)))
                    let initial = entry.id == file.id ? shown : cachedDisplay
                    return MobileReviewSeriesItem(id: entry.id, name: entry.name, initialImage: initial) {
                        if let full = try? await store.image(entry, in: chat, maxPixels: nil) { return full }
                        return try? await store.image(entry, in: chat, maxPixels: targetDisplayPixels)
                    }
                } : nil
                ImageViewer(image: shown, name: file.name, series: items, seriesIndex: seriesIndex,
                            onMarkUp: onMarkUp,
                            onComment: { store.composer(for: chat).add($0) })
            }
        }
        // Mark Up and Comment from the context menu both open the unified MobileReviewView.
        .background {
            Color.clear.fullScreenCover(item: $commenting) { request in
                let activeImage: UIImage? = {
                    if case .image(let img, _) = request.source { return img }
                    return original ?? image
                }()
                MobileReviewView(
                    source: request.source,
                    extras: activeImage.map { MobileReviewExtras(image: $0) },
                    initialTool: request.initialTool
                ) { store.composer(for: chat).add($0) }
            }
        }
        .contextMenu {
            if image != nil {
                Button { viewing = true } label: { Label("View", systemImage: "arrow.up.left.and.arrow.down.right") }
                Button {
                    Task { if let full = await full() { commenting = MobileReviewRequest(source: .image(full, name: file.name), initialTool: .pen) } }
                } label: { Label("Mark Up", systemImage: "pencil.tip.crop.circle") }
                Button {
                    Task { if let full = await full() { commenting = MobileReviewRequest(source: .image(full, name: file.name), initialTool: .comment) } }
                } label: { Label("Comment", systemImage: "text.bubble") }
                Button { Task { if let full = await full() { UIPasteboard.general.image = full } } } label: { Label("Copy", systemImage: "doc.on.doc") }
            }
        }
        // The viewer opens on the shown copy and sharpens to the original when it arrives;
        // once closed, release the full-resolution bitmap so heavy chats don't pin it in RAM.
        .onChange(of: viewing) { _, open in
            if open { if series.count <= 1 { Task { _ = await full() } } } else { original = nil }
        }
        .onChange(of: commenting == nil) { _, closed in
            if closed { original = nil }
        }
        .modifier(ImageVisibility(report: { now in
            visibilityObserved = true
            if now != visible {
                MobileImageTrace.note(file.name, now ? "in view" : "out of view")
                skipAutomatic = false
            }
            visible = now
            if now {
                releaseTask?.cancel()
                releaseTask = nil
                if image == nil, loadedKey == imageKey, let cached = MobileImageCache.shared.memoryImage(imageKey) {
                    image = cached
                }
            } else {
                scheduleOffscreenRelease()
            }
        }))
        // Instant disk-cache hit on mount (e.g., pre-cached by Rich Push or in-app prefetch)
        // regardless of visibility callbacks.
        .task(id: imageKey) {
            guard image == nil else { return }
            if let cached = await MobileImageCache.shared.loadImage(imageKey) {
                if cached.size.height > 0 { aspect = cached.size.width / cached.size.height }
                image = cached
                loadedKey = imageKey
            }
        }
        // Automatic: while in view and the app is in front, unless a tapped download has it.
        .task(id: LoadRequest(key: imageKey, eligible: loadsAutomatically, retry: retry, host: store.connection?.hosts.first)) {
            await loadAutomatically()
        }
        // A tapped download pauses in the background and starts over on coming back; it also
        // starts over when the phone finds a better address for the Mac.
        .onChange(of: app.isBackground) { _, background in
            if background { manual?.cancel() } else { resumeManual("back in front") }
        }
        .onChange(of: app.isActive) { _, active in if active { resumeManual("active") } }
        .onChange(of: store.connection?.hosts.first) { resumeManual("address changed", restart: true) }
        .onAppear { MobileImageTrace.note(file.name, "appeared (\(image == nil ? "no picture" : "showing"))") }
        .onDisappear {
            releaseTask?.cancel()
            releaseTask = nil
            MobileImageTrace.note(file.name, "disappeared")
        }
    }

    /// After an image stays scrolled out of view for a few seconds, drop its @State bitmaps
    /// (keeping its aspect ratio and disk/RAM cache) so long image-heavy chats stay light.
    private func scheduleOffscreenRelease() {
        releaseTask?.cancel()
        guard image != nil || original != nil else { return }
        releaseTask = Task {
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled, !visible, !viewing, commenting == nil, !requested else { return }
            image = nil
            original = nil
        }
    }

    /// Download, Restart Download and Tap to retry: starts at once, whatever the viewport or
    /// app-state signals say, and always shows progress, the picture or an error.
    private func tapped(_ button: String) {
        MobileImageTrace.note(file.name, "tapped \(button) (visible \(visible), active \(app.isActive), background \(app.isBackground))")
        requested = true
        failed = false; loading = true; received = 0; expected = 0
        startManual()
    }

    private func startManual() {
        manual?.cancel()
        manual = Task { await fetch(manual: true) }
    }

    /// A tapped download that was paused (or, with `restart`, is still going) starts again.
    private func resumeManual(_ why: String, restart: Bool = false) {
        guard requested, image == nil, !app.isBackground else { return }
        guard restart || activeLoad == nil else { return }
        MobileImageTrace.note(file.name, "tapped download restarts: \(why)")
        startManual()
    }

    /// Automatic work follows viewport visibility and the app being in front. Recent rows
    /// at the bottom of a chat start immediately even before a visibility callback arrives,
    /// unless a DEBUG test explicitly simulates missing visibility.
    private var loadsAutomatically: Bool {
        let missingVisTest: Bool = {
            #if DEBUG
            return ProcessInfo.processInfo.environment["CHATTERBOX_TEST_IMAGE_VISIBILITY"] == "missing"
            #else
            return false
            #endif
        }()
        let inView = visible || (isRecent && !visibilityObserved && !missingVisTest)
        return inView && app.isActive && !requested
    }

    private var imageKey: String {
        MobileImageCache.key(chat: chat, file: file, size: String(targetDisplayPixels))
    }

    /// "42% · 120 KB of 290 KB", or just the data so far while the total isn't known.
    private var progressText: String {
        let size = ByteCountFormatter(); size.countStyle = .file
        guard expected > 0 else { return received > 0 ? "\(size.string(fromByteCount: received)) downloaded" : "Starting\u{2026}" }
        let percent = Int((Double(min(received, expected)) / Double(expected) * 100).rounded())
        return "\(percent)% \u{00B7} \(size.string(fromByteCount: received)) of \(size.string(fromByteCount: expected))"
    }

    private func loadAutomatically() async {
        guard !Task.isCancelled else { return }
        resetIfChanged()
        guard loadsAutomatically else {
            if !requested, image == nil {
                MobileImageTrace.note(file.name, "waiting: visible \(visible), active \(app.isActive)")
            }
            return
        }
        if skipAutomatic { skipAutomatic = false; return }
        guard image == nil else { return }
        if let cached = await MobileImageCache.shared.loadImage(imageKey) {
            if cached.size.height > 0 { aspect = cached.size.width / cached.size.height }
            image = cached
            MobileImageTrace.note(file.name, "loaded (cache)")
            return
        }
        await fetch(manual: false)
    }

    /// A changed file (a render redone under the same name) drops the picture shown.
    private func resetIfChanged() {
        guard loadedKey != imageKey else { return }
        image = nil
        original = nil
        failed = false
        loadedKey = imageKey
    }

    /// One attempt, then two short retries for transient failures. An automatic load is
    /// cancelled with its view task (leaving view, the app leaving the front); a tapped one
    /// only by the background or its own restart.
    private func fetch(manual: Bool) async {
        guard !Task.isCancelled else { return }
        resetIfChanged()
        let loadID = UUID()
        activeLoad = loadID
        failed = false
        loading = true; received = 0; expected = 0
        defer {
            if activeLoad == loadID { loading = false; activeLoad = nil }
        }
        MobileImageTrace.note(file.name, "loading (\(manual ? "tapped" : "automatic"), host \(store.connection?.hosts.first ?? "none"))")
        for delay in [0.0, 0.75, 2.0] {
            do {
                try await Task.sleep(for: .seconds(delay))
                let fetched = try await store.image(file, in: chat, maxPixels: targetDisplayPixels) { got, total in
                    guard activeLoad == loadID else { return }
                    received = got; expected = total
                }
                try Task.checkCancellation()
                if let fetched {
                    if fetched.size.height > 0 { aspect = fetched.size.width / fetched.size.height }
                    image = fetched
                    if manual { requested = false }
                    MobileImageTrace.note(file.name, "loaded")
                    return
                }
                MobileImageTrace.note(file.name, "got data that isn't a picture")
            } catch {
                // Cancellation is ordinary (scrolling away, a restart), not a broken image.
                if Task.isCancelled { MobileImageTrace.note(file.name, "cancelled"); return }
                MobileImageTrace.note(file.name, "failed: \(error.localizedDescription.prefix(120))")
            }
        }
        guard activeLoad == loadID else { return }
        failed = true
        if manual { skipAutomatic = true; requested = false }
    }
}

/// The session's Brief, as on the Mac: the assignment, the tools to use, the key files.
private struct MobileBriefEditor: View {
    @Binding var text: String
    let isSet: Bool
    let save: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextEditor(text: $text).frame(minHeight: 180).accessibilityIdentifier("brief-text")
                } footer: {
                    Text("Claude and Codex both get it, and keep it across an agent switch. It reaches the agent with your next message.")
                }
                if isSet {
                    Section { Button("Clear Brief", role: .destructive) { save(""); dismiss() } }
                }
            }
            .navigationTitle("Note").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Save") { save(text); dismiss() } }
            }
        }
        .presentationDetents([.medium, .large])
    }
}



/// Keeps the open Duo's rail showing this session's buttons while it's on screen: registered
/// on appearing and when the layout turns wide, taken away on leaving, and put back if the
/// rail ever loses them meanwhile.
private struct RailHooks: ViewModifier {
    let chat: UUID
    let tab: String
    let wide: Bool
    let register: () -> Void
    @State private var shown = false

    func body(content: Content) -> some View {
        content
            .onAppear { shown = true; register() }
            .onChange(of: wide) { register() }
            .onDisappear { shown = false; MobileRail.shared.hide(chat, in: tab) }
            .onChange(of: MobileRail.shared.sessions[tab]?.chat) { _, now in if now == nil, shown { register() } }
    }
}

/// A swipe that starts at the right edge and moves left runs `open` (the session's sidebar).
/// A thin strip along the edge takes it, so taps and scrolling elsewhere are untouched.
private struct RightEdgeOpens: ViewModifier {
    let enabled: Bool
    let open: () -> Void

    func body(content: Content) -> some View {
        content.overlay(alignment: .trailing) {
            if enabled {
                Color.clear
                    .frame(width: 18)
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 12).onEnded { drag in
                        if drag.translation.width < -50, abs(drag.translation.height) < 80 { open() }
                    })
                    .accessibilityHidden(true)
            }
        }
    }
}
