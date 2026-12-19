import AVFoundation
import ImageIO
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

    static func make(from data: Data, name: String) -> PendingImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 192,
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let thumb = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return PendingImage(preview: UIImage(cgImage: thumb), upload: .init(name: name, data: data))
    }
}

struct PickedMovie: Transferable {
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

/// Captures a still photo with the device camera and returns full-resolution image data.
struct MobileCameraPicker: UIViewControllerRepresentable {
    let onCapture: (Data, String) -> Void
    @Environment(\.dismiss) private var dismiss

    static var isAvailable: Bool { UIImagePickerController.isSourceTypeAvailable(.camera) }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.mediaTypes = [UTType.image.identifier]
        picker.allowsEditing = false
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {}

    final class Coordinator: NSObject, UINavigationControllerDelegate, UIImagePickerControllerDelegate {
        let parent: MobileCameraPicker
        init(_ parent: MobileCameraPicker) { self.parent = parent }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            parent.dismiss()
        }

        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            if let image = info[.originalImage] as? UIImage {
                if let data = image.jpegData(compressionQuality: 0.92) {
                    parent.onCapture(data, "Photo.jpg")
                } else if let data = image.pngData() {
                    parent.onCapture(data, "Photo.png")
                }
            }
            parent.dismiss()
        }
    }
}

/// Invalidates queued scroll work when the reader drags or a newer follow request replaces it.
/// Reference-typed so every drag update doesn't redraw the chat.
final class ScrollWork {
    enum ScrollDirection: Equatable { case up, down }

    struct PositionState: Equatable {
        var bottom: BottomPosition
        var pastReplyStart: Bool
        var liveDirection: ScrollDirection?
    }

    var generation = 0
    var request = 0
    var dragging = false
    var interacting = false
    var ignoreNextSettle = false
    var following = true
    var pinUntil: Date = .distantPast
    weak var scrollView: UIScrollView?
    var covered = false
    private var frames: [UUID: CGRect] = [:]
    private var prependAnchor: (id: UUID, minY: CGFloat)?
    private var translationPivotY: CGFloat?
    private var offsetPivotY: CGFloat?
    private(set) var liveDragDirection: ScrollDirection?
    private(set) var lastDragDirection: ScrollDirection?

    @MainActor func beginInteraction(at offsetY: CGFloat) {
        interacting = true
        ignoreNextSettle = false
        offsetPivotY = offsetY
        liveDragDirection = nil
        lastDragDirection = nil
    }

    @MainActor func endInteraction() {
        interacting = false
        offsetPivotY = nil
        translationPivotY = nil
        liveDragDirection = nil
        lastDragDirection = nil
    }

    @MainActor func resetDragDirection() {
        offsetPivotY = nil
        translationPivotY = nil
        liveDragDirection = nil
        lastDragDirection = nil
    }

    /// Updates live drag direction from `DragGesture.translation.height` with a 12pt reversal hysteresis.
    /// Negative translation (finger moving up) scrolls down toward newer messages; positive scrolls up.
    @MainActor @discardableResult
    func updateDragTranslation(_ translationY: CGFloat) -> ScrollDirection? {
        let threshold: CGFloat = 12
        if translationPivotY == nil {
            translationPivotY = 0
        }
        guard let pivot = translationPivotY else { return liveDragDirection }
        switch liveDragDirection {
        case nil:
            if translationY <= pivot - threshold {
                liveDragDirection = .down
                lastDragDirection = .down
                translationPivotY = translationY
            } else if translationY >= pivot + threshold {
                liveDragDirection = .up
                lastDragDirection = .up
                translationPivotY = translationY
            }
        case .down:
            if translationY < pivot {
                translationPivotY = translationY
            } else if translationY >= pivot + threshold {
                liveDragDirection = .up
                lastDragDirection = .up
                translationPivotY = translationY
            }
        case .up:
            if translationY > pivot {
                translationPivotY = translationY
            } else if translationY <= pivot - threshold {
                liveDragDirection = .down
                lastDragDirection = .down
                translationPivotY = translationY
            }
        }
        return liveDragDirection
    }

    /// Updates live scroll direction from `contentOffset.y` while the user is actively dragging,
    /// handling reversals even when a child control swallows SwiftUI's `DragGesture`.
    @MainActor func trackInteractiveOffset(_ offsetY: CGFloat) {
        guard interacting else { return }
        let threshold: CGFloat = 12
        if offsetPivotY == nil {
            offsetPivotY = offsetY
            return
        }
        guard let pivot = offsetPivotY else { return }
        switch liveDragDirection {
        case nil:
            if offsetY >= pivot + threshold {
                liveDragDirection = .down
                lastDragDirection = .down
                offsetPivotY = offsetY
            } else if offsetY <= pivot - threshold {
                liveDragDirection = .up
                lastDragDirection = .up
                offsetPivotY = offsetY
            }
        case .down:
            if offsetY > pivot {
                offsetPivotY = offsetY
            } else if offsetY <= pivot - threshold {
                liveDragDirection = .up
                lastDragDirection = .up
                offsetPivotY = offsetY
            }
        case .up:
            if offsetY < pivot {
                offsetPivotY = offsetY
            } else if offsetY >= pivot + threshold {
                liveDragDirection = .down
                lastDragDirection = .down
                offsetPivotY = offsetY
            }
        }
    }

    /// True when `id` has been measured and its top edge is already at or above the visible
    /// viewport top (with an 8pt tolerance), so jumping to `id` would move upward or nowhere.
    @MainActor func isAtOrPast(_ id: UUID) -> Bool {
        guard let top = topGap, let frame = frames[id] else { return false }
        return frame.minY <= top + 8
    }

    // Leave the arrow available for the last few lines, even when incoming
    // messages should already follow. Allow for a fractional layout offset.
    enum BottomPosition: Equatable {
        case above, near, end

        init(gap: CGFloat) {
            self = gap <= 1 ? .end : gap < 40 ? .near : .above
        }
    }

    @MainActor var bottomPosition: BottomPosition? {
        guard let view = scrollView else { return nil }
        let end = view.contentSize.height + view.adjustedContentInset.bottom
        return BottomPosition(gap: end - view.contentOffset.y - view.bounds.height)
    }

    @MainActor var topGap: CGFloat? {
        guard let view = scrollView else { return nil }
        return view.contentOffset.y + view.adjustedContentInset.top
    }

    @MainActor func beginPrependAnchor(id: UUID) {
        if let frame = frames[id] {
            prependAnchor = (id, frame.minY)
        }
    }

    @MainActor func clearPrependAnchor() {
        prependAnchor = nil
    }

    /// Measured vertical span from `items[start]` through the last measured row in `items[start...]`.
    @MainActor func measuredSpan(from start: Int, in items: [Companion.Item]) -> CGFloat? {
        guard start < items.count, let first = frames[items[start].id] else { return nil }
        var maxY = first.maxY
        for item in items[start...] {
            if let frame = frames[item.id] { maxY = max(maxY, frame.maxY) }
        }
        let span = maxY - first.minY
        return span > 0 ? span : nil
    }

    /// Returns the previous prompt/response stop above either the last explicit up-jump stop
    /// or the current viewport top edge (with an 8pt tolerance so an already-aligned row steps above it).
    @MainActor func previousStop(in stops: [Companion.Item], after currentID: UUID?) -> Companion.Item? {
        guard !stops.isEmpty else { return nil }
        if let currentID, let idx = stops.firstIndex(where: { $0.id == currentID }) {
            return idx > 0 ? stops[idx - 1] : nil
        }
        if let top = topGap {
            var sawMeasured = false
            var candidate: Companion.Item?
            for stop in stops {
                if let frame = frames[stop.id] {
                    sawMeasured = true
                    if frame.minY < top - 8 {
                        candidate = stop
                    }
                }
            }
            if sawMeasured { return candidate }
        }
        return stops.last
    }

    /// Snap the underlying UIScrollView to its exact bottom when SwiftUI's ScrollViewProxy
    /// stops short after dynamic layout or safe-area inset updates.
    @MainActor func snapToBottomIfNeeded() {
        guard let view = scrollView, !dragging, !view.isTracking, !view.isDragging else { return }
        view.layoutIfNeeded()
        let endY = max(-view.adjustedContentInset.top,
                       view.contentSize.height + view.adjustedContentInset.bottom - view.bounds.height)
        if endY - view.contentOffset.y > 0.5 {
            view.setContentOffset(CGPoint(x: view.contentOffset.x, y: endY), animated: false)
        }
    }

    /// Compensate only for layout changes entirely above the reader while reading older rows.
    /// Never fight a finger, momentum, or active bottom-following.
    @MainActor func measured(_ id: UUID, frame new: CGRect) {
        if let anchor = prependAnchor, anchor.id == id {
            let delta = new.minY - anchor.minY
            if delta > 0.5, let view = scrollView {
                prependAnchor = nil
                frames[id] = new
                view.contentOffset.y += delta
                return
            }
        }
        guard let old = frames.updateValue(new, forKey: id),
              let view = scrollView, !following, !dragging, !view.isTracking, !view.isDragging,
              !view.isDecelerating, old.width == new.width, old.height > 0,
              old.maxY <= view.contentOffset.y + view.adjustedContentInset.top,
              abs(new.height - old.height) > 0.5 else { return }
        view.contentOffset.y += new.height - old.height
    }
}

/// Reports whether the visible part of a scroll view is within a couple of lines of its end,
/// whether the reader is already past the start of the latest reply, and tracks live drag
/// direction (including mid-drag reversals) without redrawing on every scroll frame.
private struct NearBottom: ViewModifier {
    var scrollWork: ScrollWork
    var replyStartID: UUID?
    var report: (ScrollWork.PositionState) -> Void
    var onScrollingDown: () -> Void
    var onScrollingUp: () -> Void
    var onNearTop: (CGFloat) -> Void
    var settled: (ScrollWork.BottomPosition, CGFloat, ScrollWork.ScrollDirection?) -> Void
    @State private var dragStartY: CGFloat?

    @available(iOS 18, *)
    private func position(_ geometry: ScrollGeometry) -> ScrollWork.BottomPosition {
        // The scroll view extends behind the composer and any queued prompts.
        let end = geometry.contentSize.height + geometry.contentInsets.bottom
        return .init(gap: end - geometry.contentOffset.y - geometry.containerSize.height)
    }
    @available(iOS 18, *)
    private func topDistance(_ geometry: ScrollGeometry) -> CGFloat {
        geometry.contentOffset.y + geometry.contentInsets.top
    }
    func body(content: Content) -> some View {
        if #available(iOS 18, *) {
            content.onScrollGeometryChange(for: ScrollWork.PositionState.self) { geometry in
                scrollWork.trackInteractiveOffset(geometry.contentOffset.y)
                let bottom = scrollWork.bottomPosition ?? position(geometry)
                let pastReply = replyStartID.map { scrollWork.isAtOrPast($0) } ?? true
                return ScrollWork.PositionState(
                    bottom: bottom,
                    pastReplyStart: pastReply,
                    liveDirection: scrollWork.interacting ? scrollWork.liveDragDirection : nil
                )
            } action: { _, newState in
                report(newState)
            }
            .onScrollPhaseChange { oldPhase, phase, context in
                let current = scrollWork.bottomPosition ?? position(context.geometry)
                let y = context.geometry.contentOffset.y
                let top = topDistance(context.geometry)
                switch phase {
                case .tracking, .interacting:
                    // Always reset baseline on a new touch (including catching a decelerating scroll).
                    if oldPhase != .tracking && oldPhase != .interacting {
                        dragStartY = y
                        scrollWork.beginInteraction(at: y)
                    }
                case .decelerating:
                    scrollWork.interacting = false
                    let direction = scrollWork.lastDragDirection ?? {
                        guard let start = dragStartY else { return nil }
                        if y - start >= 12 { return .down }
                        if start - y >= 12 { return .up }
                        return nil
                    }()
                    if direction == .down, current != .end {
                        onScrollingDown()
                    } else if direction == .up {
                        onScrollingUp()
                    }
                    if top <= 180, direction == .up || (dragStartY.map({ y < $0 - 6 }) ?? false) {
                        onNearTop(top)
                    }
                case .idle:
                    let delta = dragStartY.map { y - $0 } ?? 0
                    let direction = scrollWork.lastDragDirection ?? (delta >= 12 ? .down : delta <= -12 ? .up : nil)
                    dragStartY = nil
                    scrollWork.endInteraction()
                    settled(current, delta, direction)
                    if top <= 180, direction == .up || (direction == nil && delta <= 0) {
                        onNearTop(top)
                    }
                case .animating:
                    break
                }
            }
        } else {
            content
        }
    }
}

/// Start at the end. Keep later size changes from moving someone reading earlier rows.
private struct TranscriptAnchors: ViewModifier {
    var following: Bool
    func body(content: Content) -> some View {
        if #available(iOS 18, *) {
            content.defaultScrollAnchor(.bottom)
                .defaultScrollAnchor(following ? .bottom : .top, for: .sizeChanges)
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

/// Build each large section in its own SwiftUI body pass. Building the screen,
/// inset and editor together can exhaust the main thread stack on device in Dev.
/// Keep the type boundary outside the editor so its focus and draft survive updates.
private struct ChatDetailSection: View {
    let content: () -> AnyView
    var body: some View { content() }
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
    @State private var bottomPosition: ScrollWork.BottomPosition = .end
    @State private var pastLatestReplyStart = false
    private var atBottom: Bool { bottomPosition == .end }
    @State private var followingNewest = true
    private enum ScrollJump { case hidden, up, reply, end }
    @State private var scrollJump: ScrollJump = .hidden
    @State private var lastUpJumpID: UUID?
    private var latestReplyStartID: UUID? { MobileReplyTarget(rows: visibleItems).start()?.id }
    // A live turn can grow beyond the viewport, and when the reader is already at or past
    // the start of the latest reply (or there isn't one), the down arrow goes straight to the end
    // rather than jumping backward/upward.
    private var jumpToEnd: Bool {
        scrollJump != .up && (summary.isRunning || scrollJump == .end || bottomPosition == .near || pastLatestReplyStart)
    }
    // A short reply fills the viewport with padding. Its top can register as
    // near the bottom even though the next tap still needs to remove that gap.
    private var showScrollToBottom: Bool { scrollJump == .up || scrollJump == .end || (scrollJump == .reply && !atBottom) }
    private var scrollJumpIcon: String {
        if scrollJump == .up { return "arrow.up" }
        return jumpToEnd ? "arrow.down.to.line" : "arrow.down"
    }
    private var scrollJumpLabel: String {
        if scrollJump == .up { return "Jump to previous message" }
        return jumpToEnd ? "Scroll to bottom" : "Jump to latest reply"
    }
    private var scrollJumpHint: String {
        if scrollJump == .up { return "Jumps to the previous prompt or response" }
        return jumpToEnd ? "Follows the newest messages" : "Tap again to scroll to the bottom"
    }
    @State private var scrollToBottomHideTask: Task<Void, Never>?
    /// Counts the reader's drags: scroll work queued before one is dropped.
    @State private var scrollWork = ScrollWork()
    @State private var lastAutoLoadedAnchor: UUID?
    @State private var submissionGeneration = 0
    @State private var layoutRequests = 0
    /// Only an explicit first arrow tap needs space below a short answer.
    @State private var replyJumpID: UUID?
    @Environment(\.scenePhase) private var scenePhase
    @State private var error: String?
    @State private var retryingRateLimit = false
    @FocusState private var composing: Bool
    @AppStorage(MobileAppearance.keyboardButtonKey, store: AppPreferences.defaults)
    private var keyboardButton: MobileAppearance.KeyboardButtonPosition = .right
    @State private var keyboardVisible = false
    @State private var keyboardHeight: CGFloat = 0
    @State private var latestQueueEvent: QueueEnqueueEvent?
    @State private var queueCheckFlash = false
    @State private var queueCheckTask: Task<Void, Never>?
    private var keyboardShown: Bool { composing || keyboardVisible }
    /// The sketch canvas, when open.
    @State private var sketch: SketchRequest?
    /// A pending image in the composer, tapped to add notes before sending.
    @State private var annotatingPending: PendingImage?
    @State private var preparingVideos = 0
    private var attachmentProblem: String? {
        get { composerState.attachmentProblem }
        nonmutating set { composerState.attachmentProblem = newValue }
    }
    private var preparingMedia: Bool { preparingVideos > 0 || !photoPicks.isEmpty }
    @State private var photoPicks: [PhotosPickerItem] = []
    @State private var takingPhoto = false
    @State private var choosingPhotos = false
    @State private var choosingFiles = false
    @State private var reviewingFile: Companion.File?
    /// Web link tapped in the transcript: lets you open in Agent Browser or Safari.
    @State private var pendingWebLink: URL?
    /// Shown when submitting a new prompt while a queue already exists, letting the user choose Do Now vs Add to Queue.
    @State private var confirmingQueueChoice = false
    @State private var showingSettings = false
    @State private var showingGeminiMediaInfo = false
    @State private var renaming = false
    @State private var newTitle = ""
    /// The Brief editor, and its text while editing.
    @State private var editingBrief = false
    @State private var briefText = ""
    @State private var askingSidequest = false
    @State private var askingSidechat = false
    @State private var creatingSidechat = false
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
    @State private var queueCollapseToken = 0
    /// Keeps keyboard overlap subtracted from the active question composer height.

    private var pendingQuestion: Companion.Item? {
        detail?.items.first { $0.kind == .questions && $0.asyncQuestionState == nil && $0.isPending && !($0.questions ?? []).isEmpty }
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
    private var geminiMedia: GeminiMediaBudget? {
        guard summary.backend == "gemini", let detail else { return nil }
        return GeminiMediaBudget(bytes: detail.geminiMediaBytes ?? 0, exceeded: detail.geminiMediaExceeded == true)
    }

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
            history.refresh(in: store, force: true)
            error = nil
        }
        .onChange(of: composerState.sendPending) { _, pending in if pending { sendIfPending() } }
        // The Desk says which task this session carries (its menu's task items).
        .task(id: chat.id) { _ = try? await store.desk() }
        .safeAreaInset(edge: .bottom) { ChatDetailSection { AnyView(composer) } }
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
                    reviewingFile = file
                } else { error = "That file is no longer listed in this chat. Refresh the chat and try again." }
                return .handled
            }
            // The service resolves local Markdown destinations to file IDs. An unconverted
            // path (removed file or older Mac) has no meaning on the phone.
            if scheme.isEmpty || scheme == PathLinks.scheme {
                error = "This file isn’t available from your Mac. Check that it still exists and refresh the chat."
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
                    let target = link.absoluteString
                    let chatID = chat.id
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(150))
                        store.openAgentBrowser(for: chatID, url: target)
                    }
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
        .fullScreenCover(item: $reviewingFile) { file in MobileLinkedFileViewer(file: file, chat: chat.id) }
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
        .fileImporter(isPresented: $choosingFiles, allowedContentTypes: [.image, .movie], allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result else { return }
            for url in urls {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                   exceedsFileLimit(size, name: url.lastPathComponent) { continue }
                let ext = url.pathExtension.lowercased()
                let utType = UTType(filenameExtension: ext)
                let isVideo = MediaKind.videoExtensions.contains(ext) || utType?.conforms(to: .movie) == true || utType?.conforms(to: .video) == true
                if isVideo {
                    let temp = FileManager.default.temporaryDirectory.appendingPathComponent("file-\(UUID().uuidString).\(ext.isEmpty ? "mp4" : ext)")
                    let copied = (try? FileManager.default.copyItem(at: url, to: temp)) != nil
                    if copied { Task { await addVideo(at: temp, name: url.lastPathComponent) } }
                    else { attachmentProblem = "Couldn't read \(url.lastPathComponent)." }
                } else {
                    let data = try? Data(contentsOf: url)
                    if let data { addImage(data, name: url.lastPathComponent) }
                    else { attachmentProblem = "Couldn't read \(url.lastPathComponent)." }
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
        ChatDetailSection { AnyView(chatBody) }
        .navigationTitle(chatNavigationTitle)
        .navigationBarTitleDisplayMode(.inline)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { barWidth = $0 }
        .onGeometryChange(for: Bool.self) { $0.safeAreaInsets.trailing >= 40 } action: { hasSideRail = $0 }
        .toolbar { chatToolbar }
        .modifier(WideChatHeader(column: aboutColumn) { titleButton } trailing: {
            HStack(spacing: 8) {
                // In a split view the list already supplies search beside the thread.
                if aboutColumn?.listShelf == true && aboutColumn?.listShown == false {
                    MobileThreadSearchButton(open: open)
                }
                browserButton
                if summary.isRunning { stopTurnButton }
            }
        })
        .alert("Restart Thread?", isPresented: $confirmingRestart) {
            Button("Restart Thread") { controlSession(restart: true) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This interrupts any active reply and reconnects this session. History and your draft are kept; send a message to continue.")
        }
        .alert("Gemini media \u{00B7} \(geminiMedia?.label ?? "0 / 24 MB")", isPresented: $showingGeminiMediaInfo) {
            if !summary.isRunning, let media = geminiMedia, media.bytes > 0 || media.isFull {
                Button("Clear Media") { clearGeminiMedia() }
            }
            if detail?.canFork == true {
                Button("Fork Session") { forkChat() }
            }
            Button("Done", role: .cancel) {}
        } message: {
            if let media = geminiMedia, media.isFull {
                Text(summary.isRunning
                     ? "This Gemini session reached its 24 MB inline media limit. Wait for the current reply to finish, then clear media."
                     : "This Gemini session reached its 24 MB inline media limit. Clear media to continue right here at 0 / 24 MB while keeping your conversation history.")
            } else {
                Text("Gemini allows up to 24 MB of cumulative inline images per session. Clear media anytime to reset to 0 / 24 MB while keeping your history.")
            }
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
        .modifier(MobileSidechatPrompt(presented: $askingSidechat, creating: $creatingSidechat, parent: chat.id, open: open))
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

    private var visibleItems: [Companion.Item] {
        let question = pendingQuestion?.id
        return (detail?.items ?? []).filter { !$0.isQueued && $0.id != question }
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
                        if history.loadingEarlier {
                            ProgressView().controlSize(.small)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 4)
                                .accessibilityIdentifier("loading-earlier-messages")
                        } else if !history.canLoadEarlier && detail.earlierCount > 0 {
                            Text("\(detail.earlierCount) earlier messages are on the Mac.")
                                .font(.caption).foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity)
                        }
                        MobileTranscriptRows(
                            items: visibleItems,
                            chat: chat.id,
                            backend: colorBackend,
                            actions: actions,
                            replyJumpID: replyJumpID, scrollWork: scrollWork,
                            // The trailing gap and bottom marker take 31pt. A live
                            // turn also has the spinner row and a second gap.
                            jumpHeight: max(0, chatHeight - 31 - (summary.isRunning ? 36 : 0))
                        )
                        .equatable()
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
                    } else if error == nil && history.problem == nil {
                        ProgressView().frame(maxWidth: .infinity)
                    }
                    if let delayed = store.delayedPrompts[chat.id] {
                        MobileDelayedPromptRow(
                            prompt: delayed,
                            backend: colorBackend,
                            onRecall: { recallDelayedPrompt() },
                            onSendNow: {
                                followSubmission()
                                Task {
                                    await store.flushDelayedPrompt(
                                        for: chat.id,
                                        now: false,
                                        onDelivered: { history.apply($0); error = nil },
                                        onError: { error = $0 }
                                    )
                                }
                            }
                        )
                        .id("delayed-\(delayed.id)")
                    }
                    if let error = error ?? history.problem { MobileProblemCard(error) }
                    // Include the bottom margin in the target, so scrolling reaches the true end.
                    Color.clear.frame(height: 1).padding(.bottom, 16).id("bottom")
                }
                .padding(.horizontal, 16).padding(.top, 16)
                // A readable width on iPad, centered.
                .frame(maxWidth: 760)
                .frame(maxWidth: .infinity)
                .coordinateSpace(name: "transcriptContent")
                .background {
                    TranscriptBackSwipe(scrollWork: scrollWork) {
                        if keyboardShown { dismissKeyboard() }
                        if let aboutColumn, aboutColumn.listShelf {
                            withAnimation(.snappy(duration: 0.25)) { aboutColumn.listShown = true }
                        } else {
                            closeChat()
                        }
                    }
                }
            }
            .accessibilityIdentifier("chatTranscript")
            .modifier(NearBottom(scrollWork: scrollWork, replyStartID: latestReplyStartID, report: { state in
                bottomPosition = scrollWork.bottomPosition ?? state.bottom
                pastLatestReplyStart = latestReplyStartID.map { scrollWork.isAtOrPast($0) } ?? state.pastReplyStart
                if let direction = state.liveDirection {
                    if direction == .down && !atBottom {
                        revealScrollToBottom()
                    } else if direction == .up {
                        revealScrollUp()
                    }
                }
                if atBottom && scrollJump != .end && scrollJump != .up { hideScrollToBottom() }
            }, onScrollingDown: {
                syncScrollPosition()
                revealScrollToBottom()
            }, onScrollingUp: {
                syncScrollPosition()
                revealScrollUp()
            }, onNearTop: { top in
                autoLoadEarlierIfNeeded(topGap: top)
            }, settled: { reported, delta, direction in
                // SwiftUI's phase geometry can count space covered by the composer
                // and queue twice. Use the transcript's actual inset and offset.
                bottomPosition = scrollWork.bottomPosition ?? reported
                pastLatestReplyStart = latestReplyStartID.map { scrollWork.isAtOrPast($0) } ?? true
                if scrollWork.ignoreNextSettle {
                    scrollWork.ignoreNextSettle = false
                    scrollWork.dragging = false
                    return
                }
                guard scrollJump != .end else { return }
                let wasDragging = scrollWork.dragging
                scrollWork.dragging = false
                if !wasDragging && followingNewest {
                    if atBottom { hideScrollToBottom() }
                    return
                }
                if direction == .up {
                    revealScrollUp()
                    if showScrollToBottom { scheduleHideScrollToBottom() }
                } else if atBottom {
                    hideScrollToBottom()
                } else if direction == .down {
                    revealScrollToBottom()
                    scheduleHideScrollToBottom()
                } else if showScrollToBottom {
                    // Never snap-hide on finger lift: keep visible for 3s unless at the bottom.
                    scheduleHideScrollToBottom()
                }
                guard wasDragging else { return }
                if (direction == .up || (direction == nil && delta <= 0)),
                   (scrollWork.topGap ?? .infinity) <= 180, history.canLoadEarlier {
                    followingNewest = false
                    scrollWork.following = false
                    autoLoadEarlierIfNeeded()
                    return
                }
                // Use where the transcript settled, even after a bounce or a small drag.
                followingNewest = bottomPosition != .above
            }))
            // Reading takes over until the reader returns to the end or explicitly jumps there.
            .simultaneousGesture(DragGesture(minimumDistance: 10).onChanged { drag in
                scrollWork.generation += 1
                scrollWork.dragging = true
                scrollWork.ignoreNextSettle = false
                scrollWork.following = false
                scrollWork.pinUntil = .distantPast
                history.keepReadingPosition = true
                lastUpJumpID = nil
                if replyJumpID != nil {
                    replyJumpID = nil
                }
                if keyboardShown { dismissKeyboard() }
                syncScrollPosition()
                if scrollJump == .end {
                    scrollJump = atBottom ? .hidden : .reply
                }
                followingNewest = false
                let direction = scrollWork.updateDragTranslation(drag.translation.height)
                if direction == .down && !atBottom {
                    revealScrollToBottom()
                } else if direction == .up {
                    revealScrollUp()
                }
            }.onEnded { drag in
                // Short drags can end without an idle phase. iOS 17 has no phase
                // callback at all. Use the same end test once momentum stops.
                let towardNewest = (scrollWork.lastDragDirection ?? (drag.translation.height < 0 ? .down : .up)) == .down
                finishDragIfNeeded(towardNewest: towardNewest)
            })
            .modifier(TranscriptAnchors(following: followingNewest))
            .scrollDismissesKeyboard(.immediately)
            .refreshable { await refresh(force: true) }
            .onChange(of: detail?.revision) {
                guard !scrollWork.covered else { return }
                prefetchNewestGridMedia()
                if followingNewest { scrollOnce(proxy, to: "bottom", anchor: .bottom) }
            }
            .onChange(of: followingNewest) {
                history.keepReadingPosition = !followingNewest
                scrollWork.following = followingNewest
            }
            .onChange(of: history.isCached) { _, cached in
                if !cached && followingNewest { pin(proxy, for: 1.5) }
            }
            .onAppear {
                prefetchNewestGridMedia()
                scrollWork.covered = false
                // A preview can cover the chat while it receives a new reply.
                // Keep the follow state the reader had before opening it.
                if followingNewest { pin(proxy, for: 1.5) }
            }
            .onDisappear {
                scrollWork.covered = true
                history.keepReadingPosition = true
                scrollWork.generation += 1
                scrollWork.dragging = false
                hideScrollToBottom()
                keyboardVisible = false
                keyboardHeight = 0
            }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { note in
                keyboardVisible = true
                updateKeyboardHeight(from: note)
            }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { note in
                updateKeyboardHeight(from: note)
            }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
                keyboardVisible = false
                keyboardHeight = 0
            }
            // The jump button stays on the right regardless of the keyboard preference.
            .overlay(alignment: .bottomTrailing) {
                HStack(spacing: 0) {
                    if keyboardButton != .left { Spacer(minLength: 0) }
                    if keyboardShown && keyboardButton != .none {
                        Button {
                            dismissKeyboard()
                        } label: {
                            Image(systemName: "keyboard.chevron.compact.down")
                                .font(.system(size: 16, weight: .semibold))
                                .frame(width: 42, height: 42)
                                .background(.regularMaterial, in: Circle())
                                .overlay(Circle().strokeBorder(Color.primary.opacity(0.14)))
                                .shadow(color: .black.opacity(0.22), radius: 6, y: 2)
                                .frame(width: 56, height: 56)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .transition(.scale(scale: 0.6).combined(with: .opacity))
                        .accessibilityLabel("Hide keyboard")
                        .accessibilityHint("Closes the keyboard")
                        .accessibilityIdentifier("dismiss-keyboard")
                    }
                    if keyboardButton == .left { Spacer(minLength: 0) }
                    if showScrollToBottom && detail != nil {
                        Button {
                            jumpInTranscript(proxy)
                        } label: {
                            Image(systemName: scrollJumpIcon)
                                .font(.system(size: 16, weight: .semibold))
                                .frame(width: 42, height: 42)
                                .background(.regularMaterial, in: Circle())
                                .overlay(Circle().strokeBorder(Color.primary.opacity(0.14)))
                                .shadow(color: .black.opacity(0.22), radius: 6, y: 2)
                                .frame(width: 56, height: 56)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .transition(.scale(scale: 0.6).combined(with: .opacity))
                        .accessibilityLabel(scrollJumpLabel)
                        .accessibilityHint(scrollJumpHint)
                        .accessibilityIdentifier("scroll-to-bottom")
                    }
                }
                .environment(\.layoutDirection, .leftToRight)
                .padding(.horizontal, 4)
                .padding(.bottom, 2)
                .animation(.easeOut(duration: 0.18), value: keyboardShown)
                .animation(.easeOut(duration: 0.18), value: showScrollToBottom)
                .animation(.easeOut(duration: 0.18), value: atBottom)
            }
            .onChange(of: submissionGeneration) {
                guard submissionGeneration == scrollWork.generation else { return }
                pin(proxy, for: 1.5)
            }
            // About's Outputs: the message a file or draft is in.
            .onChange(of: revealRequest) { _, id in
                guard let id else { return }
                revealRequest = nil
                hideScrollToBottom()
                followingNewest = false
                scrollWork.generation += 1
                withAnimation(.easeInOut(duration: 0.3)) { proxy.scrollTo(id, anchor: .top) }
            }
            // The message box resizing the list: keep a reader at the end there, not one above it.
            .onChange(of: layoutRequests) { maintainPosition(proxy) }
            .onChange(of: composing) { maintainPosition(proxy) }
            .onChange(of: keyboardHeight) { maintainPosition(proxy) }
            .onChange(of: scenePhase) { _, phase in
                guard phase == .active else { return }
                // App/overlay return must not take a reader away from older messages.
                if followingNewest { pin(proxy, for: 1.5) }
            }
        }
    }

    private func syncScrollPosition() {
        if let position = scrollWork.bottomPosition, position != bottomPosition {
            bottomPosition = position
        }
        let pastReply = latestReplyStartID.map { scrollWork.isAtOrPast($0) } ?? true
        if pastReply != pastLatestReplyStart {
            pastLatestReplyStart = pastReply
        }
    }

    private func finishDragIfNeeded(towardNewest: Bool) {
        guard scrollWork.dragging else { return }
        let generation = scrollWork.generation
        Task { @MainActor in
            repeat {
                try? await Task.sleep(for: .milliseconds(80))
                guard scrollWork.dragging, scrollWork.generation == generation else { return }
            } while scrollWork.scrollView?.isDecelerating == true || scrollWork.scrollView?.isDragging == true
            scrollWork.dragging = false
            scrollWork.endInteraction()
            syncScrollPosition()
            if !towardNewest {
                revealScrollUp()
                if showScrollToBottom { scheduleHideScrollToBottom() }
                if (scrollWork.topGap ?? .infinity) <= 180, history.canLoadEarlier {
                    // Keep reading position above the bottom so auto-loading the previous turn works
                    // even when the initial two turns fit inside one viewport.
                    followingNewest = false
                    scrollWork.following = false
                    autoLoadEarlierIfNeeded()
                    return
                }
            }
            followingNewest = bottomPosition != .above
            if atBottom && scrollJump != .up {
                hideScrollToBottom()
            } else {
                if towardNewest && !atBottom { revealScrollToBottom() }
                if showScrollToBottom { scheduleHideScrollToBottom() }
            }
        }
    }

    private func revealScrollUp() {
        guard detail != nil else { return }
        let stops = MobileTurnTargets(rows: visibleItems).stops()
        guard scrollWork.previousStop(in: stops, after: nil) != nil || history.canLoadEarlier else {
            if scrollJump == .up { hideScrollToBottom() }
            return
        }
        scrollToBottomHideTask?.cancel()
        scrollToBottomHideTask = nil
        replyJumpID = nil
        lastUpJumpID = nil
        if scrollJump != .up { scrollJump = .up }
    }

    private func revealScrollToBottom() {
        syncScrollPosition()
        guard !atBottom, detail != nil, scrollJump != .end else { return }
        scrollToBottomHideTask?.cancel()
        scrollToBottomHideTask = nil
        lastUpJumpID = nil
        if scrollJump == .hidden || scrollJump == .up { scrollJump = .reply }
    }

    private func scheduleHideScrollToBottom(after seconds: Double = 3.0) {
        scrollToBottomHideTask?.cancel()
        scrollToBottomHideTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            if scrollWork.dragging { return }
            scrollJump = .hidden
            lastUpJumpID = nil
            if replyJumpID != nil {
                replyJumpID = nil
                DispatchQueue.main.async {
                    syncScrollPosition()
                }
            }
        }
    }

    private func hideScrollToBottom() {
        scrollToBottomHideTask?.cancel()
        scrollToBottomHideTask = nil
        lastUpJumpID = nil
        if replyJumpID != nil {
            replyJumpID = nil
        }
        if scrollJump != .hidden { scrollJump = .hidden }
    }

    private func dismissKeyboard() {
        composing = false
        keyboardVisible = false
        keyboardHeight = 0
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }

    private func updateKeyboardHeight(from notification: Notification) {
        guard let endFrame = notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }
        let windowHeight = (UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).first(where: \.isKeyWindow)?.bounds.height) ?? UIScreen.main.bounds.height
        let overlap = max(0, windowHeight - endFrame.minY)
        keyboardHeight = overlap
        if overlap == 0 { keyboardVisible = false }
    }

    private func maintainPosition(_ proxy: ScrollViewProxy) {
        if followingNewest { pin(proxy, for: 1.5) }
    }

    private func autoLoadEarlierIfNeeded(topGap: CGFloat? = nil) {
        guard history.canLoadEarlier, !history.loadingEarlier, !followingNewest, !scrollWork.dragging else { return }
        guard let gap = scrollWork.topGap ?? topGap, gap <= 180 else { return }
        guard let anchorID = visibleItems.first?.id, anchorID != lastAutoLoadedAnchor else { return }
        lastAutoLoadedAnchor = anchorID
        scrollWork.generation += 1
        scrollWork.beginPrependAnchor(id: anchorID)
        Task {
            let loaded = await history.loadEarlier(in: store)
            if !loaded {
                lastAutoLoadedAnchor = nil
                scrollWork.clearPrependAnchor()
            }
        }
    }

    private func interruptTranscriptScroll() {
        scrollWork.generation += 1
        let wasMoving = scrollWork.dragging
            || scrollWork.interacting
            || scrollWork.scrollView?.isDecelerating == true
            || scrollWork.scrollView?.isDragging == true
        scrollWork.dragging = false
        scrollWork.interacting = false
        scrollWork.resetDragDirection()
        if wasMoving {
            scrollWork.ignoreNextSettle = true
        }
        scrollWork.pinUntil = .distantPast
        scrollWork.clearPrependAnchor()
        if let view = scrollWork.scrollView, view.isDecelerating {
            view.setContentOffset(view.contentOffset, animated: false)
        }
    }

    /// Start following on submission, even if the Mac takes a while to respond.
    /// A later drag supersedes the jump and all subsequent transcript revisions respect it.
    private func followSubmission() {
        interruptTranscriptScroll()
        resumeFollowing()
        submissionGeneration = scrollWork.generation
    }

    private func jumpInTranscript(_ proxy: ScrollViewProxy) {
        if scrollJump == .up {
            jumpUpInTranscript(proxy)
            return
        }
        interruptTranscriptScroll()
        let reply = MobileReplyTarget(rows: visibleItems).start()
        let atOrPastReply = reply.map { scrollWork.isAtOrPast($0.id) } ?? true
        guard !jumpToEnd, !atOrPastReply, let reply else {
            pin(proxy, for: 1.2)
            return
        }
        scrollJump = .end
        followingNewest = false
        scrollWork.following = false
        history.keepReadingPosition = true
        replyJumpID = reply.id
        scroll(proxy, to: reply.id, anchor: .top, for: 1.5)
        scheduleHideScrollToBottom()
    }

    private func jumpUpInTranscript(_ proxy: ScrollViewProxy) {
        interruptTranscriptScroll()
        followingNewest = false
        scrollWork.following = false
        history.keepReadingPosition = true
        replyJumpID = nil
        let stops = MobileTurnTargets(rows: visibleItems).stops()
        if let target = scrollWork.previousStop(in: stops, after: lastUpJumpID) {
            lastUpJumpID = target.id
            scrollJump = .up
            scroll(proxy, to: target.id, anchor: .top, for: 0.4)
            let hasMoreAbove = scrollWork.previousStop(in: stops, after: target.id) != nil || history.canLoadEarlier
            scheduleHideScrollToBottom(after: hasMoreAbove ? 3.0 : 1.2)
            return
        }
        if history.canLoadEarlier {
            let previousFirstID = stops.first?.id
            let generation = scrollWork.generation
            scrollJump = .up
            scheduleHideScrollToBottom()
            Task { @MainActor in
                var loaded = false
                if history.loadingEarlier {
                    while history.loadingEarlier {
                        try? await Task.sleep(for: .milliseconds(50))
                    }
                    loaded = true
                } else {
                    loaded = await history.loadEarlier(in: store)
                }
                guard scrollWork.generation == generation else { return }
                guard loaded else {
                    if !history.canLoadEarlier { hideScrollToBottom() }
                    return
                }
                scrollWork.clearPrependAnchor()
                let updatedStops = MobileTurnTargets(rows: visibleItems).stops()
                let nextTarget: Companion.Item?
                if let previousFirstID, let idx = updatedStops.firstIndex(where: { $0.id == previousFirstID }), idx > 0 {
                    nextTarget = updatedStops[idx - 1]
                } else {
                    nextTarget = updatedStops.first
                }
                if let nextTarget {
                    lastUpJumpID = nextTarget.id
                    scroll(proxy, to: nextTarget.id, anchor: .top, for: 0.4)
                    scheduleHideScrollToBottom()
                }
            }
            return
        }
        hideScrollToBottom()
    }

    private func resumeFollowing() {
        if scrollJump != .hidden { hideScrollToBottom() }
        replyJumpID = nil
        history.keepReadingPosition = false
        followingNewest = true
        scrollWork.following = true
    }

    private func pin(_ proxy: ScrollViewProxy, for seconds: Double) {
        guard !scrollWork.covered else { return }
        resumeFollowing()
        scrollWork.pinUntil = Date().addingTimeInterval(seconds)
        scroll(proxy, to: "bottom", anchor: .bottom, for: seconds)
    }

    /// Lightweight scroll used on incremental streaming revisions when already following,
    /// without cancelling an in-flight `pin()` window.
    private func scrollOnce<ID: Hashable>(_ proxy: ScrollViewProxy, to target: ID, anchor: UnitPoint) {
        guard !scrollWork.covered else { return }
        let isBottom = (target as? String) == "bottom"
        if Date() < scrollWork.pinUntil {
            if isBottom {
                DispatchQueue.main.async { [work = scrollWork] in
                    guard work.following, !work.dragging else { return }
                    work.snapToBottomIfNeeded()
                    syncScrollPosition()
                }
            }
            return
        }
        scrollWork.request += 1
        let work = scrollWork, generation = work.generation
        let request = work.request
        for delay in [0.0, 0.12] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                guard work.generation == generation, work.request == request else { return }
                var instant = Transaction()
                instant.disablesAnimations = true
                withTransaction(instant) {
                    proxy.scrollTo(target, anchor: anchor)
                }
                if isBottom {
                    work.snapToBottomIfNeeded()
                    syncScrollPosition()
                }
            }
        }
    }

    /// Repeat during initial layout. A reader drag or newer request cancels all retries.
    private func scroll<ID: Hashable>(_ proxy: ScrollViewProxy, to target: ID, anchor: UnitPoint, for seconds: Double) {
        scrollWork.request += 1
        let work = scrollWork, generation = work.generation
        let request = work.request
        let isBottom = (target as? String) == "bottom"
        for delay in [0, 0.05, 0.15, 0.35, 0.7, 1.1] where delay <= seconds + 0.05 {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                guard work.generation == generation, work.request == request else { return }
                var instant = Transaction()
                instant.disablesAnimations = true
                withTransaction(instant) {
                    proxy.scrollTo(target, anchor: anchor)
                }
                if isBottom {
                    work.snapToBottomIfNeeded()
                    syncScrollPosition()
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

    /// The closed Duo puts header actions in the title row. iPhone uses trailing toolbar items.
    @ViewBuilder private var chatTitle: some View {
        if hasSideRail {
            HStack(spacing: 6) {
                titleButton
                Spacer(minLength: 4)
                MobileThreadSearchButton(open: open)
                browserButton
                if summary.isRunning { stopTurnButton }
            }
            // As wide as the bar allows on closed Duo: Back, Sidebar and ⋯ all sit in iOS's right rail.
            .closedDuoHeader(width: barWidth)
        } else {
            titleButton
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

    /// Permanent shortcut to the Mac's persistent Agent Browser.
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

    /// Opens or closes the session's sidebar (About). Plain system toolbar item (no custom frame
    /// or .plain style) so closed iPhone Duo places it in the right rail right below Back.
    private var sidebarButton: some View {
        Button { toggleAbout() } label: {
            Image(systemName: "sidebar.right")
                .foregroundStyle(aboutShown ? Color.accentColor : Color.primary)
        }
        .accessibilityLabel(aboutShown ? "Hide Session Sidebar" : "Session Sidebar")
        .accessibilityIdentifier("header-sidebar")
    }

    /// Tap the name for About this thread: its status and model, where it works, its task
    /// and work threads, what it made, its notes and tools.
    private var titleButton: some View {
        let headerAgent = store.latestDesk?.agents?.first(where: { $0.sessionID == chat.id })
        return Button { toggleAbout() } label: {
            HStack(spacing: 6) {
                if let headerAgent {
                    MobileAgentAvatar(agent: headerAgent, size: 24)
                }
                VStack(alignment: .leading, spacing: 0) {
                    Text(summary.project ?? summary.title).font(.headline).lineLimit(1).foregroundStyle(.primary)
                    if (store.hosts?.paired.count ?? 0) > 1 {
                        Text(store.computerLabel).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                            .accessibilityIdentifier("thread-computer")
                    }
                }
                MobileWorkingPill(count: workingCount)
                Image(systemName: aboutShown ? "chevron.up" : "chevron.down")
                    .font(.system(size: 8, weight: .bold)).foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(summary.project ?? summary.title), About this session")
        .accessibilityValue((store.hosts?.paired.count ?? 0) > 1 ? store.computerLabel : "")
        .accessibilityHint(workingCount > 0 ? "\(workingCount) work threads working" : "")
        .accessibilityIdentifier("chat-title")
    }

    private var agentIconName: String { (Backend(rawValue: summary.backend) ?? .claude).iconName }

    /// Keep the picker next to the actions for the message it will apply to.
    private var modelButton: some View {
        Button { showingSettings = true } label: {
            Group {
                if isBedrock {
                    Image(systemName: "cloud.fill")
                        .font(.system(size: 14, weight: .medium))
                } else {
                    Image(agentIconName)
                        .resizable().scaledToFit()
                        .frame(width: 16, height: 16)
                }
            }
            .foregroundStyle(agentAccent)
            .frame(width: 30, height: 30)
            .background(Circle().fill(agentAccent.opacity(0.1)))
            .overlay(Circle().strokeBorder(agentAccent, lineWidth: 1))
            .frame(width: 32, height: 32)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(detail?.options == nil)
        .accessibilityLabel("Model: " + (ChatSettingsLabels.chip(detail?.options) ?? detail?.settings ?? Backend.label(summary.backend)))
        .accessibilityHint("Opens Model & Settings")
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
            if aboutColumn == nil {
                if !hasSideRail {
                    ToolbarItem(placement: .topBarTrailing) { MobileThreadSearchButton(open: open) }
                    ToolbarItem(placement: .topBarTrailing) { browserButton }
                }
                if !hasSideRail, summary.isRunning {
                    ToolbarItem(placement: .topBarTrailing) { stopTurnButton }
                }
                ToolbarItem(placement: .topBarTrailing) { sidebarButton }
                ToolbarItem(placement: .topBarTrailing) { chatMenu }
            }
    }

    /// The session's ⋯ items: its menu here, and the open Duo's rail menu (MobileRail).
    @ViewBuilder private var chatMenuItems: some View {
            // A pending question temporarily replaces the message box.
            if pendingQuestion != nil, detail?.options != nil {
                Button { showingSettings = true } label: { Label("Model & Settings", systemImage: "slider.horizontal.3") }
            }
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
            if !summary.isSidequest, detail?.isArchived != true {
                Button { askingSidechat = true } label: { Label("Start a Sidechat", systemImage: "bubble.left.and.bubble.right") }
                    .disabled(creatingSidechat)
                    .accessibilityIdentifier("menu-start-sidechat")
            }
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
            if detail?.isArchived == true {
                Divider()
                Button { perform { try await store.setArchived(false, chat: chat.id) } } label: {
                    Label("Unarchive", systemImage: "tray.and.arrow.up")
                }
            } else if !summary.isMainChatterboxThread {
                Divider()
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
        case .startSidechat: if !creatingSidechat { askingSidechat = true }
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
            guard !summary.isMainChatterboxThread else { return }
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

    private func clearGeminiMedia() {
        perform { try await store.clearGeminiMedia(chat.id) }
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
            sendQueuedNow: { item in
                ActiveDraftEditors.commitAll()
                followSubmission()
                perform { try await store.sendQueuedNow(item, in: chat.id) }
            },
            editItem: { item, text in
                store.submitItemEdit(item, in: chat.id, text: text) { result in
                    switch result {
                    case .success(let detail):
                        history.apply(detail)
                        error = nil
                    case .failure(let err):
                        error = err.localizedDescription
                    }
                }
            },
            markUp: { image in sketch = SketchRequest(background: image) },
            send: { text in
                followSubmission()
                perform { try await store.send(text, images: [], now: false, to: chat.id) }
            },
            copyToPrompt: { text in
                draft = SendDelayPreference.combine(draft, with: text)
                composing = true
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

    private var countdownImages: [PendingImage] { store.delayedPrompts[chat.id]?.images ?? [] }

    private var uploadUsage: PromptUpload {
        PromptUpload(bytes: (countdownImages + pendingImages).reduce(0) { $0 + $1.upload.data.count })
    }

    private var canSend: Bool {
        !sending && !retryingRateLimit && !preparingMedia && !uploadUsage.isOver && (!draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !pendingImages.isEmpty)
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
                followSubmission()
                Task {
                    defer { retryingRateLimit = false }
                    do {
                        history.apply(try await store.retryRateLimit(offer, in: chat.id))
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
                                     openBrowser: { store.openAgentBrowser(for: chat.id) },
                                     backend: colorBackend, menu: AnyView(chatMenuItems.environment(store))), in: railTab)
    }

    private func markChatSeen() {
        store.seenReplies.markSeen(chat.id)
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
        ActiveDraftEditors.commitAll()
        let state = composerState
        let rawText = state.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawImages = state.images
        guard !preparingMedia, !uploadUsage.isOver else { return }
        guard !rawText.isEmpty || !rawImages.isEmpty else { return }

        if !now, !queue, SendDelayPreference.isEnabled, !rawText.hasPrefix("!") {
            state.text = ""
            state.images = []
            followSubmission()
            let generation = scrollWork.generation
            store.stageDelayedPrompt(
                for: chat.id,
                text: rawText,
                images: rawImages,
                seconds: SendDelayPreference.seconds,
                onDelivered: { result in
                    history.apply(result, preserveReading: scrollWork.generation != generation)
                    error = nil
                },
                onError: { error = $0 }
            )
            return
        }

        if !queue, store.delayedPrompts[chat.id] != nil {
            state.text = ""
            state.images = []
            followSubmission()
            let generation = scrollWork.generation
            await store.flushDelayedPrompt(
                for: chat.id,
                appendingText: rawText,
                images: rawImages,
                now: now && summary.isRunning,
                onDelivered: { result in
                    history.apply(result, preserveReading: scrollWork.generation != generation)
                    error = nil
                },
                onError: { error = $0 }
            )
            return
        }

        guard let submission = state.beginSend() else { return }
        followSubmission()
        let generation = scrollWork.generation
        let trimmedSubmission = submission.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if queue {
            let style = QueueAnimationPreference.style
            let event = QueueEnqueueEvent.make(
                text: trimmedSubmission,
                attachmentCount: submission.images.count,
                nextCount: queuedItems.count + 1,
                style: style
            )
            latestQueueEvent = event
            if style != .none {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
            }
            if style == .shimmerCheck {
                queueCheckTask?.cancel()
                withAnimation(.snappy(duration: 0.16)) { queueCheckFlash = true }
                queueCheckTask = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(650))
                    guard !Task.isCancelled else { return }
                    withAnimation(.easeOut(duration: 0.18)) { queueCheckFlash = false }
                }
            }
        }
        // If offline items are already waiting for this chat, append in FIFO order right away and try flushing.
        if !trimmedSubmission.hasPrefix("!"), !store.offlineQueued(for: chat.id).isEmpty {
            state.finish(submission)
            store.enqueueOffline(text: trimmedSubmission, images: submission.images.map(\.upload), for: chat.id)
            error = nil
            Task { await store.flushOfflineQueue() }
            return
        }
        do {
            let result = try await store.send(trimmedSubmission,
                                              images: submission.images.map(\.upload), now: now, queue: queue, sendNext: sendNext, to: chat.id)
            state.finish(submission)
            history.apply(result, preserveReading: scrollWork.generation != generation)
            error = nil
        } catch let mobileError as MobileError where mobileError.isUnreachable && !trimmedSubmission.hasPrefix("!") {
            // Mac is unreachable: hold on-device so it's never forgotten, and push to the Mac's Queue on reconnect.
            state.finish(submission)
            store.enqueueOffline(text: trimmedSubmission, images: submission.images.map(\.upload), for: chat.id)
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

    /// Only the preview is scaled. The upload keeps the original container, tracks and bytes.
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

    /// Keep the encoded representation supplied by Photos, Files, drop or paste.
    private func addImage(_ data: Data, name: String) {
        guard !exceedsFileLimit(data.count, name: name) else { return }
        guard let pending = PendingImage.make(from: data, name: name) else {
            attachmentProblem = "Couldn't read \(name)."
            return
        }
        pendingImages.append(pending)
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
        let availableHeight = windowHeight - keyboardHeight
        let maxQuestionHeight = max(160, availableHeight - (keyboardHeight > 0 ? 120 : 170))
        let hasBackgroundTasks = !(detail?.backgroundTasks ?? []).isEmpty
        return VStack(alignment: .leading, spacing: 8) {
            if let detail, pendingQuestion != nil,
               detail.turnStartedAt != nil || hasBackgroundTasks || detail.contextFraction != nil {
                ChatStatusBar(detail: detail).padding(.horizontal, 4)
            } else if let detail, hasBackgroundTasks {
                ChatStatusBar(detail: detail).padding(.horizontal, 4)
            }
            if let questionItem = pendingQuestion, let questions = questionItem.questions, !questions.isEmpty {
                QuestionsCard(
                    item: questionItem,
                    questions: questions,
                    maxScrollHeight: maxQuestionHeight,
                    keyboardVisible: keyboardVisible,
                    onDismissKeyboard: { dismissKeyboard() }
                ) { actions.answer(questionItem.id, $0) }
                .id(questionItem.id)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("active-question-composer")
            } else {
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
                    PromptUploadMeter(usage: uploadUsage, accent: agentAccent, includesDelayed: !countdownImages.isEmpty)
                }
                if let steps = detail?.nextSteps, !steps.isEmpty, !summary.isRunning, dismissedSteps != steps { nextStepsChips(steps) }
                if draft.hasPrefix("!") {
                    Label("Runs in your shell on the Mac\(detail?.folder.map { " in " + ($0 as NSString).abbreviatingWithTildeInPath } ?? ""). The output goes to the agent with your next message.",
                          systemImage: "terminal")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if !commandMatches.isEmpty { commandMenu }
                if let media = geminiMedia, media.isFull {
                    geminiMediaFullBanner(media, canFork: detail?.canFork == true, isRunning: summary.isRunning)
                }
                ChatDetailSection { AnyView(composerRow) }
            }
        }
        .onChange(of: pendingQuestion?.id) { _, id in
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
        store.pasteClipboard(into: chat.id, imagesOnly: true)
    }

    private func openCamera() {
        dismissKeyboard()
        guard MobileCameraPicker.isAvailable else {
            attachmentProblem = "Camera isn't available on this device."
            return
        }
        takingPhoto = true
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

    /// Images and videos waiting to be sent, mirroring desktop's compact horizontal AttachmentChip
    /// (`[28×28 thumb | name | ✎ | ⊗]`): tap an image chip to add notes/markup, tap × to drop one.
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
                        } else {
                            Button { annotatingPending = pending } label: {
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
                            .accessibilityHint("Opens notes and markup for this image")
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
                        ProgressView()
                            .controlSize(.small)
                        Text("Preparing files\u{2026}")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color(uiColor: .secondarySystemFill)))
                }
            }
            .padding(.vertical, 2)
        }
        .accessibilityIdentifier("pending-attachment-tray")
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
                            Text("\(elapsed) \u{00B7} \(Int((fraction * 100).rounded()))%")
                                .monospacedDigit()
                        } else {
                            Text(elapsed)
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
            .accessibilityIdentifier("composer-status")
        }
    }

    @ViewBuilder
    private func geminiMediaStatusButton(_ detail: Companion.ChatDetail) -> some View {
        if let media = geminiMedia {
            let tint: Color = media.isFull ? .red : media.isWarning ? .orange : agentAccent
            let textColor: Color = media.isFull ? .red : media.isWarning ? .orange : .secondary
            Button { showingGeminiMediaInfo = true } label: {
                HStack(spacing: 4) {
                    ZStack {
                        Circle().stroke(Color.secondary.opacity(0.25), lineWidth: 2)
                        Circle().trim(from: 0, to: max(0.02, media.fraction))
                            .stroke(tint, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                    }
                    .frame(width: 12, height: 12)
                    .accessibilityHidden(true)
                    Image(systemName: media.isFull ? "photo.badge.exclamationmark" : "photo")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(textColor)
                    Text(detail.turnStartedAt != nil ? "\(min(100, media.percent))%" : media.label)
                        .monospacedDigit()
                        .foregroundStyle(textColor)
                }
                .font(.caption)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .padding(.vertical, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Gemini media \(media.label)")
            .accessibilityIdentifier("gemini-media-status")
        }
    }

    private func geminiMediaFullBanner(_ media: GeminiMediaBudget, canFork: Bool, isRunning: Bool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "photo.badge.exclamationmark")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.red)
            VStack(alignment: .leading, spacing: 1) {
                Text("Gemini media full")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                Text(isRunning
                     ? "Wait for reply, then clear media."
                     : "Resets to 0 / 24 MB; keeps history.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            if !isRunning {
                Button { clearGeminiMedia() } label: {
                    Label("Clear Media", systemImage: "eraser")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(Color.red))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("gemini-media-clear")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.red.opacity(0.12)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.red.opacity(0.32)))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("gemini-media-full-banner")
    }

    /// Full-width stacked composer card (Shelby, 2026-12-08): queued/offline prompts dock as a
    /// flush top shelf inside the same container above the prompt box, with +, inline status
    /// (working timer + context %), and send/queue buttons tucked below.
    private var composerRow: some View {
        let offlineItems = store.offlineQueued(for: chat.id)
        let windowHeight = (UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).first(where: \.isKeyWindow)?.bounds.height) ?? UIScreen.main.bounds.height
        // Grow as tall as the expanded queue needs, up to the screen less the top bar and prompt box;
        // scroll only past that. While typing with the keyboard open, keep a single long item bounded.
        let maxQueuedHeight: CGFloat = keyboardShown
            ? max(120, windowHeight * 0.35)
            : max(180, windowHeight - 250)
        return VStack(alignment: .leading, spacing: 0) {
            if let detail, !queuedItems.isEmpty {
                MobileQueuedMessagesTray(
                    items: queuedItems,
                    sendAccent: agentAccent,
                    isRunning: summary.isRunning,
                    autoResume: detail.autoResumeQueued == true,
                    autoResumePausedReason: detail.autoResumePausedReason,
                    maxHeight: maxQueuedHeight,
                    embedded: true,
                    collapseToken: queueCollapseToken,
                    latestEnqueue: latestQueueEvent,
                    onExpand: { dismissKeyboard() },
                    onToggleAutoResume: { enabled in perform { try await store.setAutoResumeQueued(enabled, in: chat.id) } },
                    onSelectAllAutoSend: { selected in perform { try await store.setAllQueuedAutoSend(selected, in: chat.id) } },
                    onReorder: { ids in perform { try await store.reorderQueued(ids, in: chat.id) } },
                    onSend: { item in
                        ActiveDraftEditors.commitAll()
                        followSubmission()
                        perform { try await store.sendQueuedNow(item, in: chat.id) }
                    },
                    onSendNext: { item in perform { try await store.toggleSendNext(item, in: chat.id) } },
                    onSendAll: {
                        ActiveDraftEditors.commitAll()
                        followSubmission()
                        perform { try await store.sendAllQueued(in: chat.id) }
                    },
                    onEdit: { recallQueuedItem($0) },
                    onRemove: { item in perform { try await store.removeQueued(item, in: chat.id) } },
                    onClearAll: { perform { try await store.clearAllQueued(in: chat.id) } }
                )
                .id("queued-tray")
                Divider().opacity(0.55)
            }
            if !offlineItems.isEmpty {
                MobileOfflineQueueTray(
                    items: offlineItems,
                    isFlushing: store.flushingOfflineQueue,
                    embedded: true,
                    onRetry: { Task { await store.flushOfflineQueue() } },
                    onEdit: { id in
                        store.recallOfflineQueued(id)
                        composing = true
                    },
                    onRemove: { store.removeOfflineQueued($0) }
                )
                .id("offline-queued-tray")
                Divider().opacity(0.55)
            }
            VStack(alignment: .leading, spacing: 6) {
                TextField(store.delayedPrompts[chat.id] != nil
                            ? "Add to pending prompt\u{2026}"
                            : summary.isRunning ? "Queue a message while it works\u{2026}" : "Message",
                          text: Binding(get: { draft }, set: { draft = $0 }), axis: .vertical)
                    .accessibilityLabel("Message")
                    .accessibilityIdentifier("messageComposer")
                    .lineLimit(1...6)
                    .focused($composing)
                    .onChange(of: composing) { _, focused in
                        if focused { queueCollapseToken += 1 }
                    }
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
                    Button { openCamera() } label: { Label("Take Photo", systemImage: "camera") }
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
                    geminiMediaStatusButton(detail)
                }

                Spacer(minLength: 4)
                modelButton

                if defaultsToQueue {
                    Button { Task { await send(now: false, queue: true, sendNext: true, bypassQueuePrompt: true) } } label: {
                        Image(systemName: "arrow.turn.down.right")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(canQueue ? Color.primary.opacity(0.85) : Color.secondary)
                            .frame(width: 30, height: 30)
                            .background(Circle().fill(Color.primary.opacity(canQueue ? 0.15 : 0.11)))
                            .frame(width: 32, height: 32)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!canQueue)
                    .accessibilityLabel("Send Next")
                    .accessibilityHint("Queues this message to send right after the current reply finishes")
                    .accessibilityIdentifier("sendNextComposerMessage")

                    Button { Task { await send(queue: true, bypassQueuePrompt: true) } } label: {
                        let showCheck = queueCheckFlash
                        Image(systemName: showCheck ? "checkmark" : (sending ? "ellipsis" : "clock.fill"))
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle((canQueue || showCheck) ? Color.white : Color.secondary)
                            .frame(width: 30, height: 30)
                            .background(Circle().fill(showCheck ? Color.green : (canQueue ? agentAccent : Color.primary.opacity(0.11))))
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
                                Label("Send Next (after this reply)", systemImage: "arrow.turn.down.right")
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
                        let showCheck = queueCheckFlash
                        Image(systemName: showCheck ? "checkmark" : "clock.fill")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(showCheck ? Color.white : (canQueue ? Color.primary.opacity(0.85) : Color.secondary))
                            .frame(width: 30, height: 30)
                            .background(Circle().fill(showCheck ? Color.green : Color.primary.opacity(canQueue ? 0.15 : 0.11)))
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
                        MobileComposerSendIcon(accent: agentAccent, canSend: canSend, sending: sending)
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
        }
        .background(Color(uiColor: .secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(agentAccent.opacity(0.35), lineWidth: 1))
        .overlay(QueueComposerFeedbackOverlay(event: latestQueueEvent, accent: agentAccent))
    }
}

/// Subtle, low-contrast report card for multi-line / formatted background updates in mobile transcripts.
