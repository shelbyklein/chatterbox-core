import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct ChatView: View {
    @Environment(AppModel.self) private var model
    /// The small chat floating over a page: fewer controls, tighter margins.
    @Environment(\.compactChat) private var compact
    @Environment(\.commandCenterTile) private var tileContext
    private var tileActive: Bool { tileContext?.isActive ?? true }
    private var handlesKeyboard: Bool { tileActive && NSApp.keyWindow?.windowNumber == windowNumber }
    @Environment(\.openWindow) private var openWindow
    @Environment(\.chatSwitchCoordinator) private var switchCoordinator
    private var switchingChats: Bool { switchCoordinator?.switching ?? false }
    let session: ChatSession
    /// Isolated composer state: owned by `ChatView` as a reference and observed ONLY inside
    /// `ChatComposerPanel`, so typing, modifier holds (`⌘`/`⇧⌘`), focus, and attachment changes
    /// never invalidate `ChatView.body` or rebuild visible `ItemView`s.
    @State private var composerState: ChatComposerState
    /// Stable reference-type resolver passed to transcript rows via `.environment`, avoiding
    /// environment invalidations on every render or streaming chunk.
    @State private var replyResolver: ReplyActionResolver?

    private let sidebar: AnyView?
    private let standaloneWindow: Bool
    /// In the main window, beside the window's own sidebar (ContentView's mainDetail).
    private let mainWindow: Bool
    /// The main window's chat, with its sidebar here or beside it.
    private var isMainChat: Bool { sidebar != nil || mainWindow }

    /// Text and files waiting for this session's message box (see ComposerInsertion).
    private func takeInsertion() {
        guard let insertion = model.composerInsertion, insertion.session == session.id else { return }
        model.composerInsertion = nil
        composerState.attachments += insertion.attachments.filter { !composerState.attachments.contains($0) }
        let text = insertion.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty {
            composerState.draft = composerState.draft.isEmpty ? text + "\n\n" : composerState.draft + "\n\n" + text + "\n\n"
        }
        composerState.focused = true
    }

    init(session: ChatSession, sidebar: AnyView? = nil, standaloneWindow: Bool = false, mainWindow: Bool = false) {
        self.standaloneWindow = standaloneWindow
        self.sidebar = sidebar
        self.mainWindow = mainWindow
        self.session = session
        _composerState = State(initialValue: ChatComposerState(draft: session.draft, attachments: session.draftAttachments))
    }
    /// The right panel's widths: a page preview or Issues.
    private var inspectorSize: InspectorSize {
        preview != nil ? InspectorSize(minimum: 360, ideal: 620, maximum: 1400)
            : InspectorSize(minimum: 300, ideal: 380, maximum: 640)
    }
    private var inspectorOpen: Bool { issuesPanel.isOpen || preview != nil }
    private func closeInspector() {
        issuesPanel.isOpen = false; preview = nil
    }
    @ViewBuilder private var inspectorContent: some View {
        if let preview {
            WebPaneView(page: preview) { self.preview = nil }
        } else {
            IssuesPanel(session: session, panel: issuesPanel)
        }
    }
    /// The thread sidebar (ThreadSidebar.swift): in the full chat view, not tiles or the small
    /// floating chat. Docked when the chat has room for it beside the transcript, else a slide-over.
    private var hasThreadSidebar: Bool { !compact && tileContext == nil }
    static let threadSidebarDockWidth: CGFloat = ChatView.minWidth + ThreadSidebar.width + 120
    @AppStorage("threadSidebarOpen") private var threadSidebarOpen = true
    @State private var threadSidebarOverlay = false
    @State private var chatAreaWidth: CGFloat = 1200
    @State private var showingAutomations = false
    /// Renaming in place from the title (double-click).
    @State private var editingTitle = false
    @State private var titleDraft = ""
    @FocusState private var titleFieldFocused: Bool
    /// A peek (PeekPanel.swift) takes the same column while it's open; Back brings About back.
    private var peeking: Bool { !PeekStore.shared.panel(of: session.id).tabs.isEmpty }
    private var threadSidebarDocked: Bool { hasThreadSidebar && !peeking && threadSidebarOpen && chatAreaWidth >= Self.threadSidebarDockWidth }

    private var chatContent: some View {
        HStack(spacing: 0) {
            chatMain
            if threadSidebarDocked {
                Divider()
                threadSidebar(overlay: false)
            }
        }
        .overlay(alignment: .trailing) {
            if hasThreadSidebar, !peeking, threadSidebarOverlay, !threadSidebarDocked {
                ZStack(alignment: .trailing) {
                    Color.black.opacity(0.18).onTapGesture { withAnimation(.smooth(duration: 0.2)) { threadSidebarOverlay = false } }
                    threadSidebar(overlay: true)
                        .background(Color(nsColor: .windowBackgroundColor))
                        .shadow(radius: 10)
                        .transition(.move(edge: .trailing))
                }
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { chatAreaWidth = $0 }
        .onChange(of: model.threadSidebarToggleRequest) { toggleThreadSidebar() }
        .onChange(of: threadSidebarDocked) { _, docked in if docked { threadSidebarOverlay = false } }
        .sheet(isPresented: $showingAutomations) {
            if let folder = session.record.projectFolder {
                AutomationsSheet(projectFolder: folder, projectName: session.projectName).environment(model)
            }
        }
    }

    /// ⌥⌘0 or the toolbar's button: in the window in front, the sidebar shows or hides (and is
    /// remembered); in one too narrow for it, it slides over and back.
    private func toggleThreadSidebar() {
        guard hasThreadSidebar, NSApp.keyWindow == nil || NSApp.keyWindow?.windowNumber == windowNumber else { return }
        withAnimation(.smooth(duration: 0.2)) {
            if chatAreaWidth >= Self.threadSidebarDockWidth {
                threadSidebarOpen.toggle()
                threadSidebarOverlay = false
            } else {
                threadSidebarOverlay.toggle()
            }
        }
    }

    private func threadSidebar(overlay: Bool) -> some View {
        ThreadSidebar(session: session, bridge: windowToolbar ?? ownToolbar, modelSummary: modelSummary.full,
                      actions: ThreadSidebarActions(
                        showLibrary: { showingImages = true },
                        toggleTerminal: { withAnimation(.smooth(duration: 0.25)) { showingTerminal.toggle() } },
                        openImage: { url in
                            reviewing = Attachment(name: url.lastPathComponent, path: url.path,
                                                   mediaType: "image/" + url.pathExtension.lowercased(), kind: .image)
                        },
                        jumpToPin: { pinJump = $0 },
                        openAutomations: { showingAutomations = true },
                        close: {
                            withAnimation(.smooth(duration: 0.2)) {
                                if overlay { threadSidebarOverlay = false } else { threadSidebarOpen = false }
                            }
                        }),
                      overlay: overlay)
    }

    private var chatMain: some View {
        VStack(spacing: 0) {
            // Which thread this is, in the conversation itself, so a message never goes to the
            // wrong one (the window title alone was easy to miss).
            if tileContext == nil && !compact { titleHeader }
            if session.record.archivedAt != nil { archivedBanner }
            if session.record.freshStart != nil { FreshStartNotice(session: session) }
            if session.isSidequest { SidequestBanner(session: session) }
            // A work thread says whom it works for; a front thread shows one-tap pills for its open work threads.
            if session.isWorkThread && !model.isAgentWork(session) { WorkThreadBanner(session: session) }
            else { FrontWorkStrip(session: session) }
            if let context = session.record.parentContext { ParentContextBanner(context: context) }
            if session.record.backend == .claude, let status = ClaudeModels.shared.statusMessage { claudeBanner(status) }
            if session.record.backend == .codex, let status = CodexAppServer.shared.statusMessage { claudeBanner(status) }
            if find.isOpen { ChatFindBar(find: find) }
            transcript
                .overlay(alignment: .topTrailing) {
                    if showingBrowserPiP && !compact && tileContext == nil {
                        let available = chatAreaWidth - (threadSidebarDocked ? ThreadSidebar.width + 64 : 48)
                        let pipWidth = min(384, max(260, available))
                        AgentBrowserPiPView(
                            sessionID: session.id,
                            sessionTitleLookup: { id in
                                (model.sessions.first(where: { $0.id == id })
                                    ?? model.archivedSessions.first(where: { $0.id == id }))?.title
                            },
                            width: pipWidth,
                            onExpand: {
                                openSessionBrowserFullScreen()
                            },
                            onHoverChange: { hovering in
                                browserPiPHovered = hovering
                                if hovering {
                                    browserPiPHideTask?.cancel()
                                } else {
                                    scheduleHideBrowserPiP(delayMs: 110)
                                }
                            }
                        )
                        .padding(.top, 6)
                        .padding(.trailing, 16)
                        .transition(.asymmetric(
                            insertion: .scale(scale: 0.94, anchor: .topTrailing).combined(with: .opacity),
                            removal: .scale(scale: 0.94, anchor: .topTrailing).combined(with: .opacity)
                        ))
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    if !compact && tileContext == nil && !session.isSidequest {
                        GeometryReader { geometry in
                            SidequestWindows(parent: session, maxHeight: geometry.size.height - 32)
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                                .padding(16)
                        }
                    }
                }
            ThreadRestartStatus(session: session).padding(.horizontal, 20)
            if let stopStatus { Text(stopStatus).font(.caption).foregroundStyle(.secondary).padding(.horizontal, 20) }
            composer
            if showingTerminal {
                TerminalPanel(session: session, onClose: { showingTerminal = false }, pending: $terminalCommand)
            }
        }
    }


    /// Pinned messages show only in the full chat view, not tiles or compact windows.
    private var showsPins: Bool { !compact && tileContext == nil }
    /// A pin that was clicked: the transcript goes to its message.
    @State private var pinJump: UUID?
    /// The message a pin just went to, highlighted for a moment.
    @State private var flashedID: UUID?

    @State private var stopStatus: String?
    @State private var requestingStop = false
    /// Shown when submitting a new prompt while a queue already exists, letting the user choose Do Now vs Add to Queue.
    @State private var confirmingQueueChoice = false
    @State private var isDropTargeted = false
    @State private var windowNumber: Int?
    @State private var projectConflict: ChatSession?
    @State private var reviewing: Attachment?
    /// An image or PDF waiting in the composer, opened to add notes before sending.
    @State private var annotatingPending: Attachment?
    @State private var showingImages = false
    @Environment(\.chatToolbarBridge) private var windowToolbar
    /// A window without its own chat toolbar (no ContentView) still gets the controls.
    @State private var ownToolbar = ChatToolbarBridge()
    @State private var toolbarOwner = UUID()
    @State private var showingTerminal = false
    @State private var showingBrowserPiP = false
    @State private var browserIconHovered = false
    @State private var browserPiPHovered = false
    @State private var browserPiPHideTask: Task<Void, Never>? = nil
    @State private var terminalCommand: String?
    @AppStorage("terminalPanelHeight") private var terminalHeight = 260.0
    @State private var viewingDocument: LocalDocument?
    private let commands = ChatCommands.shared
    /// The Issues panel on the right (see IssuesPanel.swift).
    @State private var issuesPanel = IssuesPanelState()
    /// A page or file from the chat, open in the browser panel on the right.
    @State private var preview: WebPage?
    @State private var previewLink: PreviewLink?
    @State private var selectedPreview: (URL, PreviewDestination)?
    @State private var previewOpenError: String?
    /// Keep the recent transcript small. Only an explicit click reveals another turn or jumps via the dots rail.
    @State private var shownRowCount = ChatView.firstRows
    /// Explicit start item once the user reveals an earlier turn or jumps via the left turn-dots rail.
    @State private var shownStartID: UUID? = nil
    /// Set while fetching the previous prompt/response from the daemon after clicking "Load earlier messages".
    @State private var pendingTurnReveal = false
    /// Set while fetching earlier history to jump back to a specific dot in the left turn rail.
    @State private var pendingTurnJumpID: UUID? = nil
    /// Token invalidating older delayed scroll-to-turn retries when the user clicks again or scrolls manually.
    @State private var scrollJumpToken = UUID()
    /// True while the transcript viewport is near the newest messages; false when scrolled up reading earlier history.
    @State private var isNearBottom = true
    /// Coalesces rapid streaming auto-scrolls (~100 ms throttle) so deltas don't stack overlapping animations.
    @State private var autoScrollTask: Task<Void, Never>?
    @State private var lastAutoScrollAt: ContinuousClock.Instant?
    /// ⌘F: searching this chat (ChatFind.swift).
    @State private var find = ChatFind()
    /// Messages around a match far back in the history, drawn in place of the latest ones.
    @State private var findWindow: Range<Int>?
    static let rowPage = 12
    static let firstRows = 12
    /// Step groups you've opened.
    @State private var openStepGroups: Set<UUID> = []
    /// The "Load earlier" count, kept until the history grows (see earlierRowCount).
    @State private var earlierCountCache = EarlierCount()
    @AppStorage("readerGroupSteps") private var groupSteps = true
    @State private var retainedTranscript: UUID?
    @State private var olderPageAnchor: UUID?
    /// The chat's height, so the message box can grow to a good share of it before scrolling.
    @State private var chatHeight: CGFloat = 600
    private let appearance = ReaderStyleSettings()

    /// The narrowest the chat column goes. Nothing inside asks for more (the message box and
    /// the model line truncate instead), so the sidebar and inspector are never pushed out
    /// of the window.
    static let minWidth: CGFloat = 400

    private var chatWithLifecycle: some View {
        Group {
            if sidebar != nil || standaloneWindow || mainWindow {
                // Clicking a work thread or sidechat peeks at it in a column on the right (PeekPanel.swift).
                ChatColumns(sidebar: sidebar, chat: AnyView(chatContent.peekPanel(front: session, enabled: !compact)),
                    inspector: inspectorOpen ? AnyView(inspectorContent) : nil,
                    inspectorMinimum: inspectorSize.minimum, inspectorIdeal: inspectorSize.ideal, inspectorMaximum: inspectorSize.maximum,
                    closeInspector: closeInspector)
            } else if tileContext != nil {
                ChatColumns(chat: AnyView(chatContent), inspector: preview != nil ? AnyView(inspectorContent) : nil,
                            inspectorMinimum: 360, inspectorIdeal: 420, inspectorMaximum: 640, closeInspector: closeInspector)
            } else { chatContent }
        }
        // The title and toolbar are the window's (see ChatToolbar.swift): this chat only tells
        // it what's open. Any toolbar or title modifier in here would make SwiftUI rebuild the
        // whole toolbar each time a chat replaces this view.
        .modifier(OwnChatToolbar(enabled: tileContext == nil && windowToolbar == nil, bridge: ownToolbar))
        .modifier(ChatWindowTitle(title: session.title, embedded: tileContext != nil || windowToolbar != nil))
        .onAppear {
            if retainedTranscript == nil { model.retainTranscript(session); retainedTranscript = session.id }
            becameShown()
        }
        // Another chat and straight back can bring this view back without a second onAppear.
        .onChange(of: switchCoordinator?.generation) {
            if mainWindow && switchCoordinator?.displayedID == session.id { becameShown() }
        }
        // The window sizes its sidebar around this chat's right panel (see ChatColumns).
        .preference(key: MainInspectorKey.self, value: mainWindow && inspectorOpen ? inspectorSize : nil)
        .onChange(of: session.id) { _, id in
            if let retainedTranscript { model.releaseTranscript(retainedTranscript) }
            model.retainTranscript(session); retainedTranscript = id
            dismissBrowserPiPImmediately()
            shownStartID = nil
            shownRowCount = ChatView.firstRows
            pendingTurnReveal = false
            pendingTurnJumpID = nil
            olderPageAnchor = nil
            findWindow = nil
            isNearBottom = true
            scrollJumpToken = UUID()
            autoScrollTask?.cancel()
            autoScrollTask = nil
            composerState.draft = session.draft
            composerState.attachments = session.draftAttachments
            replyResolver = nil
            ensureReplyResolver()
        }
        .onChange(of: model.showingAgentBrowser) { _, open in
            if open { dismissBrowserPiPImmediately() }
        }
        .onDisappear {
            autoScrollTask?.cancel()
            autoScrollTask = nil
            dismissBrowserPiPImmediately()
            if let retainedTranscript { model.releaseTranscript(retainedTranscript) }
            retainedTranscript = nil
            (windowToolbar ?? ownToolbar).detach(owner: toolbarOwner)
        }
    }

    var body: some View {
        chatWithLifecycle
        .background(ChatWindowReader { windowNumber = $0.windowNumber })
        .modifier(FindShortcut(find: find, session: session, enabled: tileContext == nil))
        // Agents often link files by bare path ("/Users/…/Print.pdf"), which macOS can't open as a URL.
        .environment(\.chatFolder, session.workingFolder)
        .environment(\.runInTerminal) { command in
            terminalCommand = command
            withAnimation(.smooth(duration: 0.25)) { showingTerminal = true }
        }
        .environment(\.openURL, OpenURLAction { url in
            if let link = BrowserLink(url.absoluteString) {
                AgentBrowserClient.shared.open(link, forSession: session.id)
                model.showingAgentBrowser = true
                return .handled
            }
            let file: URL
            if url.scheme == PathLinks.scheme {
                let path = URL(fileURLWithPath: url.path)
                if !LocalDocument.supports(path), !["html", "htm", "svg"].contains(path.pathExtension.lowercased()),
                   !NSEvent.modifierFlags.contains(.command) {
                    PathLinks.reveal(url)
                    return .handled
                }
                file = path
            } else {
                if ["http", "https"].contains(url.scheme?.lowercased() ?? ""), !NSEvent.modifierFlags.contains(.command) {
                    previewLink = PreviewLink(url: url)
                    return .handled
                }
                guard let resolved = FileLink.resolve(url, in: session.workingFolder) else { return .systemAction }
                file = resolved
            }
            // Documents use a large sheet; Command-click retains external opening.
            if LocalDocument.supports(file), !NSEvent.modifierFlags.contains(.command) {
                viewingDocument = LocalDocument(url: file)
                return .handled
            }
            // Web pages and SVGs keep their live browser preview.
            if ["html", "htm", "svg"].contains(file.pathExtension.lowercased()), !NSEvent.modifierFlags.contains(.command) {
                previewLink = PreviewLink(url: file)
                return .handled
            }
            NSWorkspace.shared.open(file)
            return .handled
        })
        .sheet(item: $previewLink, onDismiss: openSelectedPreview) { link in
            PreviewDestinationChooser(url: link.url) { destination in
                selectedPreview = (link.url, destination)
                previewLink = nil
            }
        }
        .alert("Couldn't open preview", isPresented: Binding(get: { previewOpenError != nil }, set: { if !$0 { previewOpenError = nil } })) {
            Button("OK") { previewOpenError = nil }
        } message: { Text(previewOpenError ?? "") }
        .confirmationDialog(
            "You have \(session.queuedItems.count) queued message\(session.queuedItems.count == 1 ? "" : "s")",
            isPresented: $confirmingQueueChoice,
            titleVisibility: .visible
        ) {
            Button("Do Now") { submit(now: session.isRunning, queue: false, bypassQueuePrompt: true) }
            if session.isRunning {
                Button("Send Next") { submit(now: false, queue: true, sendNext: true, bypassQueuePrompt: true) }
            }
            Button("Add to Queue") { submit(now: false, queue: true, bypassQueuePrompt: true) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(session.isRunning
                 ? "Run this prompt right away (stopping the current turn), send it automatically right after this turn finishes, or add it to the queue?"
                 : "Run this prompt now or add it to the queue?")
        }
        .onChange(of: issuesPanel.isOpen) { _, open in if open { preview = nil } }
        // Re-read git when the chat opens, its folder changes, or a turn ends (the agent may have committed).
        .task(id: "\(session.record.projectFolder ?? "")|\(session.isRunning)") {
            guard let folder = session.record.projectFolder, !session.isRunning else { return }
            await GitStatusStore.shared.refresh(folder)
            session.updateGitHubRepo(from: GitStatusStore.shared.status(for: folder))
        }
        .task(id: session.record.backend == .codex ? session.record.codex?.folder : nil) {
            if session.record.backend == .codex, let folder = session.record.codex?.folder {
                await CodexAppServer.shared.refreshSkills(for: folder)
            }
        }
        // Feedback (and anything else) can drop text and files into this message box.
        .onChange(of: model.composerInsertion) { _, _ in takeInsertion() }
        .onAppear {
            takeInsertion()
            ensureReplyResolver()
        }
        .onChange(of: session.record.backend) { _, _ in
            replyResolver?.tint = appearance.style.agentColor(for: session)
        }
        .onDrop(of: [.fileURL, .image, .data], isTargeted: $isDropTargeted, perform: handleDrop)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { chatHeight = $0 }
        .sheet(item: $viewingDocument) { document in
            let window = (NSApp.mainWindow ?? NSApp.keyWindow)?.contentLayoutRect.size ?? NSSize(width: 1200, height: 800)
            DocumentViewer(document: document) { text, files in session.send(text, attachments: files) }
                .frame(width: max(600, window.width - 40), height: max(400, window.height - 40))
        }
        .sheet(isPresented: $showingImages) {
            ChatImageGallery(session: session, onOpen: { reviewing = $0 },
                             onAdd: { urls in add(urls.compactMap(importOrReport)); composerState.focused = true })
        }
        .sheet(item: $reviewing) { file in
            // As big as the window allows, so the image or document gets the most room.
            let window = (NSApp.mainWindow ?? NSApp.keyWindow)?.contentLayoutRect.size ?? NSSize(width: 1200, height: 800)
            Group {
                // A PDF's Previous and Next turn its pages.
                if file.isPDF {
                    ImageReviewView(pdf: file) { text, files in session.send(text, attachments: files) }
                } else {
                    // Previous and Next step through the chat's images, oldest to newest.
                    ImageReviewView(attachment: file, gallery: ChatImageGallery.collect(session).reversed().map(\.url)) { text, files in session.send(text, attachments: files) }
                }
            }
            .frame(width: max(900, window.width - 40), height: max(600, window.height - 40))
        }
        .sheet(item: $annotatingPending) { file in
            let window = (NSApp.mainWindow ?? NSApp.keyWindow)?.contentLayoutRect.size ?? NSSize(width: 1200, height: 800)
            Group {
                if file.isPDF {
                    ImageReviewView(pdf: file, addToPrompt: true) { text, files in applyPendingNotes(text, files: files) }
                } else {
                    ImageReviewView(attachment: file, addToPrompt: true) { text, files in applyPendingNotes(text, files: files) }
                }
            }
            .frame(width: max(900, window.width - 40), height: max(600, window.height - 40))
        }
        .alert("That folder already has a session", isPresented: Binding(get: { projectConflict != nil }, set: { if !$0 { projectConflict = nil } }), presenting: projectConflict) { owner in
            Button("Open That Session") { model.selectedID = owner.id }
            Button("Cancel", role: .cancel) {}
        } message: { owner in
            Text("\u{201C}\(owner.title)\u{201D} is bound to \(owner.record.projectFolder ?? "it"). Each project folder has one session, and you can switch models inside it.")
        }
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(Color.highlight, style: StrokeStyle(lineWidth: 2, dash: [6]))
                    .background(Color.highlight.opacity(0.06))
                    .overlay(Label("Drop to attach", systemImage: "paperclip").font(.title3).foregroundStyle(Color.highlight))
                    .padding(8)
                    .allowsHitTesting(false)
            }
        }
    }

    // MARK: - Attachments

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        var accepted = false
        for provider in providers {
            if Attachments.importDrop(provider, completion: { result in
                Task { @MainActor in
                    switch result {
                    case .success(let attachment): add([attachment])
                    case .failure(let error): composerState.attachError = error.localizedDescription
                    }
                }
            }) { accepted = true }
        }
        return accepted
    }

    private func importOrReport(_ url: URL) -> Attachment? {
        do { return try Attachments.importFile(url) } catch {
            composerState.attachError = error.localizedDescription
            return nil
        }
    }

    private func add(_ new: [Attachment]) {
        composerState.attachError = nil
        composerState.attachments += new
        composerState.focused = true
    }

    private func applyPendingNotes(_ text: String, files: [Attachment]) {
        let added = files.filter { file in !composerState.attachments.contains(where: { $0.id == file.id }) }
        if !added.isEmpty { composerState.attachments.insert(contentsOf: added, at: 0) }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            let current = composerState.draft.trimmingCharacters(in: .whitespacesAndNewlines)
            composerState.draft = current.isEmpty ? trimmed : current + "\n\n" + trimmed
        }
        composerState.focused = true
    }

    private func ensureReplyResolver() {
        if let existing = replyResolver {
            existing.tint = appearance.style.agentColor(for: session)
            return
        }
        let composer = composerState
        replyResolver = ReplyActionResolver(
            itemsProvider: { [weak session] in session?.items ?? [] },
            send: { [weak session] text in
                pinVisibleStartIfNeeded()
                isNearBottom = true
                session?.send(text)
            },
            tint: appearance.style.agentColor(for: session),
            copyToPrompt: { text in
                composer.draft = SendDelayPreference.combine(composer.draft, with: text)
                composer.focused = true
            }
        )
    }

    // MARK: - Transcript

    private func transcriptRows(_ rows: [TranscriptRow], agents: [UUID: Backend]) -> some View {
        ForEach(rows) { row in
            switch row {
            case .item(let item):
                Group {
                    if isWaitingOnYou(item) {
                        waitingMarker(item)
                    } else {
                        ItemView(item: item, isActive: session.isRunning && item.id == session.items.last?.id,
                                 agent: agents[item.id] ?? session.record.backend,
                                 onApproval: session.resolveApproval, onAnswer: session.answerQuestions,
                                 onSendNow: session.sendQueuedNow,
                                 onEditItem: session.updateItemText)
                    }
                }
                .padding(.vertical, rowPadding(item))
                .background(findHighlight([item.id]))
                .id(item.id)
            case .steps(let steps, let seconds, let active):
                StepGroup(steps: steps, seconds: seconds, isActive: active,
                          expanded: Binding(get: { openStepGroups.contains(row.id) },
                                            set: { if $0 { openStepGroups.insert(row.id) } else { openStepGroups.remove(row.id) } })) { item in
                    ItemView(item: item, isActive: active && item.id == session.items.last?.id,
                             agent: agents[item.id] ?? session.record.backend)
                        .padding(.vertical, rowPadding(item))
                }
                .padding(.vertical, appearance.style.paragraphSpacing / 2)
                .background(findHighlight(steps.map(\.id)))
                .id(row.id)
            }
        }
    }

    private func positionOnOpen(_ proxy: ScrollViewProxy) async {
        guard session.transcriptLoaded else { return }
        // Wait for the initial page, including chats loaded from the service.
        await Task.yield()
        guard !Task.isCancelled, !find.isOpen, pinJump == nil,
              !pendingTurnReveal, pendingTurnJumpID == nil else { return }
        pinVisibleStartIfNeeded()
        Diagnostics.signposts.emitEvent("Chat shown")
        keepBottom(proxy)
    }

    private func observeTranscript(_ proxy: ScrollViewProxy) -> some View {
        let loadedID: UUID? = session.transcriptLoaded ? session.id : nil
        return transcriptScroll(proxy)
            .task(id: loadedID) {
                await positionOnOpen(proxy)
            }
            .onChange(of: session.isRunning) { _, running in
                if !running { stopStatus = nil; requestingStop = false }
                // The typing dots appear when the agent starts, after the message showed: keep them in view
                // only when the reader is already following the bottom (never yank them away from earlier history).
                else {
                    scrollJumpToken = UUID()
                    if !find.isOpen && isNearBottom && !pendingTurnReveal && pendingTurnJumpID == nil { keepBottom(proxy) }
                }
            }
            .onChange(of: session.items.count) {
                pinVisibleStartIfNeeded()
                if self.find.isOpen { self.find.recompute() }
            }
            .onChange(of: session.items.last?.id) { oldID, newID in
                guard !find.isOpen, oldID != nil, newID != nil, oldID != newID else { return }
                if isNearBottom && olderPageAnchor == nil && !pendingTurnReveal && pendingTurnJumpID == nil {
                    scrollToBottom(proxy)
                }
            }
    }

    private func transcriptScroll(_ proxy: ScrollViewProxy) -> some View {
        let page = findWindow.map(windowPage) ?? transcriptPage()
        let allTurns = session.transcriptLoaded ? session.allTurns : []
        let firstShownIndex = session.transcriptStart + page.start
        return ScrollView {
            if !session.transcriptLoaded {
                VStack(spacing: 12) {
                    if let problem = session.transcriptProblem {
                        Text("Couldn’t load this conversation").font(.headline)
                        Text(problem).font(.caption).foregroundStyle(.secondary)
                        Button("Retry") { model.loadTranscript(session) }
                    } else { ProgressView("Loading recent messages…") }
                }
                .frame(maxWidth: .infinity).padding(.top, 60)
            } else if session.items.isEmpty && model.delayedPrompts[session.id] == nil {
                EmptyChatView(session: session) { composerState.draft = $0; submit() }
                    .padding(.top, 60)
            } else {
                // Only the drawn tail is grouped and badged; long histories aren't walked per render.
                // The rows take the chat's width; the widest one can't widen the column.
                FlexibleWidth {
                Group {
                let agents = page.agents
                // A bounded eager stack keeps WebKit views and hit regions in the same
                // layout pass. LazyVStack + bottom anchoring can blank the transcript
                // on macOS 26 when offscreen web previews change size.
                VStack(alignment: .leading, spacing: 0) {
                    if findWindow != nil {
                        Button { findWindow = nil; isNearBottom = true; keepBottom(proxy) } label: {
                            Label("Showing messages around a match \u{00B7} Back to latest", systemImage: "arrow.down.to.line")
                                .font(.callout)
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(Color.accentColor)
                        .frame(maxWidth: .infinity)
                        .padding(.bottom, 10)
                    }
                    // Long chats draw only their newest turns; clicking reveals the previous prompt + reply.
                    if page.hasEarlier || session.hasEarlierTranscript {
                        let earlierTurns = allTurns.filter { $0.index < firstShownIndex }
                        let previousTurn = earlierTurns.last
                        let helpText: String = {
                            if let previousTurn {
                                let more = earlierTurns.count > 1 ? " (\(earlierTurns.count) earlier turns)" : ""
                                return "Load previous prompt & reply\(more): \(previousTurn.preview)"
                            }
                            let earlier = earlierRowCount(before: page.start) + session.transcriptStart
                            return "\(earlier) earlier rows in this session"
                        }()
                        Button {
                            loadPreviousTurn(page: page, proxy: proxy)
                        } label: {
                            HStack(spacing: 6) {
                                ZStack {
                                    if session.loadingEarlierTranscript {
                                        ProgressView().controlSize(.mini)
                                    } else {
                                        Image(systemName: "arrow.up.circle")
                                    }
                                }
                                .frame(width: 14, height: 14)
                                Text(session.loadingEarlierTranscript ? "Loading earlier messages…" : "Load earlier messages")
                            }
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, minHeight: 28)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(session.loadingEarlierTranscript)
                        .frame(maxWidth: .infinity)
                        .padding(.bottom, 10)
                        .id("loadEarlierMessages")
                        .accessibilityIdentifier("loadEarlierMessages")
                        .help(helpText)
                        if let problem = session.transcriptProblem {
                            Text(problem).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    transcriptRows(page.rows, agents: agents)
                    if let delayed = model.delayedPrompts[session.id] {
                        DelayedPromptRow(
                            prompt: delayed,
                            agent: session.record.backend,
                            onRecall: { recallDelayedPrompt() },
                            onSendNow: { model.flushDelayedPrompt(for: session, now: false) }
                        )
                        .id("delayed-\(delayed.id)")
                    }
                    if session.isRunning && !isVisiblyWorking {
                        TypingIndicator()
                    }
                    // The transcript's bottom margin is this marker, so scrolling to it reaches the very end
                    // (and the view stays pinned there as the typing dots and replies arrive).
                    Color.clear.frame(height: compact ? 12 : 20).id("bottom")
                }
                }
                .padding(.horizontal, compact ? 20 : 24)
                .padding(.top, compact ? 12 : 20)
                .frame(maxWidth: appearance.style.contentWidth)
                .environment(\.readerStyle, appearance.style)
                .environment(\.bubbleTint, session.usesPC ? ReaderStyle.pcColor : session.record.bedrockModel != nil ? appearance.style.bedrockColor : nil)
                .environment(\.reviewImage, ImageReviewAction { reviewing = $0 })
                .environment(\.replyActionResolver, replyResolver)
                .environment(\.openAgentBrowser) { link in
                    AgentBrowserClient.shared.open(link, forSession: session.id)
                    model.showingAgentBrowser = true
                }
                .environment(\.pinMessage, PinMessageAction(chat: showsPins ? session.record.id : nil))
                .environment(\.openChat, OpenChatAction { [session] id in
                    if compact || tileContext != nil { model.selectedID = id } else { model.peek(id, from: session.id) }
                })
                .frame(maxWidth: .infinity)
                }
            }
        }
        .defaultScrollAnchor(.bottom)
        .modifier(TranscriptScrollTracker(isNearBottom: $isNearBottom) {
            scrollJumpToken = UUID()
        })
        .overlay(alignment: .leading) {
            if !compact, session.transcriptLoaded, findWindow == nil, allTurns.count >= 2 {
                TurnDotsRail(
                    turns: allTurns,
                    firstShownIndex: firstShownIndex,
                    loadingTurnID: pendingTurnJumpID,
                    availableHeight: chatHeight,
                    accent: appearance.style.agentColor(for: session)
                ) { turn in
                    jumpToTurn(turn, page: page, proxy: proxy)
                }
                .padding(.leading, 6)
                .zIndex(20)
            }
        }
    }

    private var transcript: some View {
        ScrollViewReader { proxy in
            observeTranscript(proxy)
            .onChange(of: model.delayedPrompts[session.id]) { _, delayed in
                if delayed != nil, !find.isOpen { isNearBottom = true; scrollToBottom(proxy) }
            }
            .onChange(of: session.historyPage) {
                if !pendingTurnReveal, pendingTurnJumpID == nil, let anchor = olderPageAnchor {
                    olderPageAnchor = nil
                    DispatchQueue.main.async { proxy.scrollTo(anchor, anchor: .top) }
                }
                if let id = pinJump { pinJump = nil; jump(to: id, proxy) }
            }
            .onChange(of: session.transcriptProblem) { _, problem in
                if problem != nil {
                    olderPageAnchor = nil
                    pendingTurnReveal = false
                    pendingTurnJumpID = nil
                }
            }
            .onChange(of: find.jumpRequest) { jumpToMatch(proxy) }
            .onChange(of: pinJump) { _, id in
                guard let id else { return }
                if !session.items.contains(where: { $0.id == id }), session.hasEarlierTranscript {
                    model.loadEarlierTranscript(session, complete: true)
                    return
                }
                pinJump = nil
                jump(to: id, proxy)
                flashedID = id
                Task { try? await Task.sleep(for: .seconds(1.6)); if flashedID == id { withAnimation { flashedID = nil } } }
            }
            // Closing find goes back to the latest messages if a match was far back.
            .onChange(of: find.isOpen) { _, open in
                if open, session.hasEarlierTranscript { model.loadEarlierTranscript(session, complete: true) }
                if !open, findWindow != nil { findWindow = nil; keepBottom(proxy) }
            }
            // The terminal takes room from the bottom: keep the newest messages in view above it.
            .onChange(of: showingTerminal) { keepBottom(proxy) }
            .onChange(of: terminalHeight) { keepBottom(proxy) }
            .onChange(of: session.items.last?.text) {
                if isNearBottom && !find.isOpen && olderPageAnchor == nil && !pendingTurnReveal && pendingTurnJumpID == nil {
                    scheduleStreamingScroll(proxy)
                }
            }
            .onChange(of: isNearBottom) { _, near in
                if !near {
                    autoScrollTask?.cancel()
                    autoScrollTask = nil
                }
            }
        }
    }

    /// Matching messages get a soft highlight; the current one, a stronger one.
    private func findHighlight(_ ids: [UUID]) -> some View {
        let current = (find.currentID.map(ids.contains) ?? false) || (flashedID.map(ids.contains) ?? false)
        let matched = current || (find.isOpen && ids.contains { find.matches.contains($0) })
        return RoundedRectangle(cornerRadius: 8)
            .fill(Color.yellow.opacity(current ? 0.22 : matched ? 0.08 : 0))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.yellow.opacity(current ? 0.7 : 0)))
            .padding(.horizontal, -8)
    }

    /// Brings the current match into view: older rows are drawn first if it's among them, and
    /// a folded group of steps holding it opens.
    private func jumpToMatch(_ proxy: ScrollViewProxy) {
        if let id = find.currentID { jump(to: id, proxy) }
    }

    /// Brings message `id` into view, drawing older rows or opening its step group as needed.
    private func jump(to id: UUID, _ proxy: ScrollViewProxy) {
        guard let index = session.items.firstIndex(where: { $0.id == id }) else { return }
        var page = currentPagingSlice()
        if page.start > index {
            // Within a few pages: draw them. Further back: show the messages around it instead.
            let grown = paging.page(session.items, limit: max(shownRowCount, page.rows.count) + 3 * Self.rowPage)
            if grown.start <= index {
                let targetStart = TranscriptPaging.isTurnPrompt(session.items[index])
                    ? index
                    : (TranscriptPaging.previousTurnStart(in: session.items, before: index) ?? index)
                shownStartID = session.items[targetStart].id
                page = paging.page(session.items, from: targetStart)
                findWindow = nil
            } else {
                let window = max(0, index - 30)..<min(session.items.count, index + 30)
                findWindow = window
                page = (paging.page(Array(session.items[window]), limit: .max).rows, window.lowerBound, false)
            }
        } else if let window = findWindow, !window.contains(index) {
            findWindow = nil
        }
        let row = page.rows.first { row in
            switch row {
            case .item(let item): item.id == id
            case .steps(let steps, _, _): steps.contains { $0.id == id }
            }
        }
        if case .steps = row, let rowID = row?.id { openStepGroups.insert(rowID) }
        let target = row?.id ?? id
        // After the newly drawn rows lay out.
        DispatchQueue.main.async {
            withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(target, anchor: .center) }
        }
    }

    /// Loads one earlier user prompt and its response above the currently shown top.
    private func loadPreviousTurn(
        page: (rows: [TranscriptRow], agents: [UUID: Backend], start: Int, hasEarlier: Bool),
        proxy: ScrollViewProxy
    ) {
        isNearBottom = false
        // Already held in memory: reveal back to the immediately preceding user prompt.
        if let prevIndex = TranscriptPaging.previousTurnStart(in: session.items, before: page.start) {
            let targetID = session.items[prevIndex].id
            let stillHasEarlier = prevIndex > 0 || session.hasEarlierTranscript
            findWindow = nil
            shownStartID = targetID
            revealLoadedTurn(targetID, keepLoadButtonVisible: stillHasEarlier, proxy: proxy)
            return
        }
        // Not in memory yet: fetch from the daemon until the previous user prompt is loaded (or start of history).
        if session.hasEarlierTranscript {
            pendingTurnReveal = true
            olderPageAnchor = page.rows.first?.id
            let beforeFirstID = session.items.first?.id
            model.loadEarlierTranscript(session, oneTurn: true) {
                guard pendingTurnReveal else { return }
                pendingTurnReveal = false
                olderPageAnchor = nil
                guard session.transcriptProblem == nil else { return }
                let boundary = beforeFirstID.flatMap { id in session.items.firstIndex(where: { $0.id == id }) } ?? page.start
                if let prevIndex = TranscriptPaging.previousTurnStart(in: session.items, before: boundary) {
                    let targetID = session.items[prevIndex].id
                    let stillHasEarlier = prevIndex > 0 || session.hasEarlierTranscript
                    shownStartID = targetID
                    revealLoadedTurn(targetID, keepLoadButtonVisible: stillHasEarlier, proxy: proxy)
                } else if let first = session.items.first {
                    shownStartID = first.id
                    revealLoadedTurn(first.id, keepLoadButtonVisible: session.hasEarlierTranscript, proxy: proxy)
                }
            }
            return
        }
        // Only leading non-user rows remain at the very start of the chat.
        if page.start > 0, let first = session.items.first {
            findWindow = nil
            shownStartID = first.id
            revealLoadedTurn(first.id, keepLoadButtonVisible: false, proxy: proxy)
        }
    }

    private func revealLoadedTurn(_ promptID: UUID, keepLoadButtonVisible: Bool, proxy: ScrollViewProxy) {
        flashedID = promptID
        let anchorID: AnyHashable = keepLoadButtonVisible ? AnyHashable("loadEarlierMessages") : AnyHashable(promptID)
        reinforceScroll(to: anchorID, proxy: proxy, animated: false)
        Task {
            try? await Task.sleep(for: .seconds(1.2))
            if flashedID == promptID { withAnimation { flashedID = nil } }
        }
    }

    /// Loads all turns back to `turn` (fetching from the daemon if needed) and scrolls straight to it.
    private func jumpToTurn(
        _ turn: RuntimeTurnSummary,
        page: (rows: [TranscriptRow], agents: [UUID: Backend], start: Int, hasEarlier: Bool),
        proxy: ScrollViewProxy
    ) {
        findWindow = nil
        isNearBottom = false
        if let idx = session.items.firstIndex(where: { $0.id == turn.id }) {
            let needsExpand = idx < page.start
            if needsExpand { shownStartID = turn.id }
            scrollToTurn(turn.id, proxy: proxy, animated: !needsExpand)
            return
        }
        guard session.hasEarlierTranscript else { return }
        pendingTurnJumpID = turn.id
        olderPageAnchor = page.rows.first?.id
        model.loadEarlierTranscript(session, untilTurnID: turn.id, untilIndex: turn.index) {
            guard pendingTurnJumpID == turn.id else { return }
            pendingTurnJumpID = nil
            olderPageAnchor = nil
            if session.items.contains(where: { $0.id == turn.id }) {
                shownStartID = turn.id
                scrollToTurn(turn.id, proxy: proxy, animated: false)
            } else if let first = session.items.first {
                shownStartID = first.id
                scrollToTurn(first.id, proxy: proxy, animated: false)
            }
        }
    }

    private func scrollToTurn(_ id: UUID, proxy: ScrollViewProxy, animated: Bool = true) {
        flashedID = id
        reinforceScroll(to: AnyHashable(id), proxy: proxy, animated: animated)
        Task {
            try? await Task.sleep(for: .seconds(1.2))
            if flashedID == id { withAnimation { flashedID = nil } }
        }
    }

    /// Scrolls to `target` at the top and reinforces across layout passes so newly inserted
    /// Markdown/step rows in a bottom-anchored ScrollView don't pull the viewport back down.
    private func reinforceScroll(to target: AnyHashable, proxy: ScrollViewProxy, animated: Bool) {
        let token = UUID()
        scrollJumpToken = token
        let delays: [Double] = animated ? [0, 0.08] : [0, 0.06, 0.18]
        for (i, delay) in delays.enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                guard scrollJumpToken == token else { return }
                if animated && i == 0 {
                    withAnimation(.easeOut(duration: 0.22)) { proxy.scrollTo(target, anchor: .top) }
                } else {
                    proxy.scrollTo(target, anchor: .top)
                }
            }
        }
    }

    /// The rows for messages `window` (a find match far back), in the transcript's shape.
    private func windowPage(_ window: Range<Int>) -> (rows: [TranscriptRow], agents: [UUID: Backend], start: Int, hasEarlier: Bool) {
        let window = window.clamped(to: 0..<session.items.count)
        let rows = paging.page(Array(session.items[window]), limit: .max).rows
        return (rows, session.agents(forItemsFrom: window.lowerBound), window.lowerBound, false)
    }

    private var paging: TranscriptPaging {
        TranscriptPaging(showThinking: appearance.showThinking, groupSteps: groupSteps, isRunning: session.isRunning,
                         liveNotes: groupSteps ? session.liveCommentaryIDs : [])
    }

    /// Locks the top of the currently visible transcript once the session has loaded so sending a
    /// new prompt never snaps the initial page forward and wipes the previous response off-screen.
    private func pinVisibleStartIfNeeded() {
        guard shownStartID == nil, session.transcriptLoaded, !session.items.isEmpty else { return }
        let initial = paging.turnAlignedInitialPage(session.items, limit: shownRowCount, hasEarlierHistory: session.hasEarlierTranscript)
        if initial.start < session.items.count {
            shownStartID = session.items[initial.start].id
        }
    }

    private func currentPagingSlice() -> (rows: [TranscriptRow], start: Int, hasEarlier: Bool) {
        if let startID = shownStartID, let idx = session.items.firstIndex(where: { $0.id == startID }) {
            return paging.page(session.items, from: idx)
        }
        return paging.turnAlignedInitialPage(session.items, limit: shownRowCount, hasEarlierHistory: session.hasEarlierTranscript)
    }

    /// The currently shown rows, and the agent each user message in them went to (worked
    /// out walking back from the agent answering now, so the drawn tail alone is enough).
    private func transcriptPage() -> (rows: [TranscriptRow], agents: [UUID: Backend], start: Int, hasEarlier: Bool) {
        let page = currentPagingSlice()
        return (page.rows, session.agents(forItemsFrom: page.start), page.start, page.hasEarlier)
    }

    /// Rows before `start`, for the "Load earlier" button; counted once per history length.
    private func earlierRowCount(before start: Int) -> Int {
        let key = "\(session.items.count)|\(start)|\(appearance.showThinking)|\(groupSteps)"
        if let cached = earlierCountCache.value, earlierCountCache.key == key { return cached }
        let count = paging.rows(Array(session.items[..<start])).count
        earlierCountCache.key = key
        earlierCountCache.value = count
        return count
    }

    /// Half the paragraph spacing above and below each row; step rows get less in compact mode.
    private func rowPadding(_ item: DisplayItem) -> CGFloat {
        let spacing = appearance.style.paragraphSpacing / 2
        let isStep = item.kind == .tool || item.kind == .thought || item.kind == .notice
            || (item.kind == .assistant && item.phase == .commentary)
        return isStep && appearance.compactSteps ? 1 : spacing
    }

    /// True when the last row already shows activity, so the typing dots would be redundant.
    private var isVisiblyWorking: Bool {
        guard let last = session.items.last(where: { (appearance.showThinking || $0.kind != .thought) && !($0.kind == .user && $0.queued == true) }) else { return false }
        switch last.kind {
        case .assistant: return last.phase == .streaming
        case .tool: return last.toolState == .running
        case .thought: return true
        case .questions, .approval: return last.approvalState == .pending
        default: return false
        }
    }

    /// Scrolls to the end while the layout settles (the terminal slides in over a moment).
    private func keepBottom(_ proxy: ScrollViewProxy) {
        let token = scrollJumpToken
        for delay in [0, 0.12, 0.28] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                guard scrollJumpToken == token, !find.isOpen, pinJump == nil else { return }
                proxy.scrollTo("bottom", anchor: .bottom)
            }
        }
    }

    private func scrollToBottom(_ proxy: ScrollViewProxy) {
        lastAutoScrollAt = .now
        withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo("bottom", anchor: .bottom) }
    }

    /// Leading + trailing 100 ms throttle so streaming tokens follow smoothly without stacking
    /// overlapping `withAnimation` scrolls on every chunk.
    private func scheduleStreamingScroll(_ proxy: ScrollViewProxy) {
        let elapsed = lastAutoScrollAt.map { $0.duration(to: .now) } ?? .milliseconds(100)
        if elapsed >= .milliseconds(100) {
            autoScrollTask?.cancel()
            autoScrollTask = nil
            scrollToBottom(proxy)
            return
        }
        guard autoScrollTask == nil else { return }
        let delay = .milliseconds(100) - elapsed
        autoScrollTask = Task { @MainActor in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            autoScrollTask = nil
            if isNearBottom && !find.isOpen && olderPageAnchor == nil && !pendingTurnReveal && pendingTurnJumpID == nil {
                scrollToBottom(proxy)
            }
        }
    }

    /// Confirm UI-to-service delivery; never claim a turn stopped before its state changes.
    private func requestStop() {
        guard !requestingStop else { return }
        requestingStop = true
        stopStatus = "Requesting stop…"
        Task { @MainActor in
            defer { requestingStop = false }
            do {
                if session.remoteCommand != nil {
                    _ = try await RuntimeClient.shared.request("stop", body: ["chatID": .string(session.id.uuidString)], timeout: .seconds(10))
                } else { session.interrupt() }
                guard session.canStop else { stopStatus = nil; return }
                stopStatus = "Stop requested. Waiting for the agent…"
                for _ in 0..<20 {
                    try await Task.sleep(for: .milliseconds(500))
                    if !session.canStop { stopStatus = nil; return }
                }
                stopStatus = "The agent hasn’t confirmed stopping. You can try Stop again."
            } catch {
                stopStatus = "Couldn’t request stop: \(error.localizedDescription)"
            }
        }
    }

    // MARK: - Composer

    // MARK: - Waiting on you

    /// Approvals and questions waiting for an answer. They're shown above the message box, not
    /// in the transcript: the transcript is a lazy list, and when rows near the bottom change
    /// height it keeps stale click positions until you scroll, so card buttons missed.
    private func isWaitingOnYou(_ item: DisplayItem) -> Bool {
        (item.kind == .approval || item.kind == .questions) && item.approvalState == .pending
    }

    /// The earliest waiting card; the rest follow once it's answered.
    private var waitingCard: DisplayItem? { session.pendingRequests.first(where: isWaitingOnYou) }
    /// True while an agent question is actively waiting for an answer, replacing the composer input.
    private var isAskingQuestion: Bool { waitingCard?.kind == .questions }

    private func waitingMarker(_ item: DisplayItem) -> some View {
        Label(item.kind == .questions ? "Waiting for your answer below" : "Waiting for your approval below",
              systemImage: "arrow.down.circle")
            .font(.callout)
            .foregroundStyle(Color.highlight)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Minimum height of the prompt text area inside the stacked composer card.
    private static let composerControlHeight: CGFloat = 24
    /// Elements above the composer align flush with the full-width stacked composer card.
    private static let composerTextLeading: CGFloat = 0

    private var waitingTray: some View {
        let maxTrayHeight = max(220, chatHeight > 0 ? chatHeight * 0.5 : 360)
        return ScrollView {
            if let item = waitingCard {
                ItemView(item: item, agent: session.record.backend,
                         onApproval: session.resolveApproval, onAnswer: session.answerQuestions)
                    .environment(\.cardFillsWidth, true)
                    .environment(\.approvalContext, ApprovalContext.context(of: session, in: model))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .id(item.id)
            }
        }
        // Tall cards (a long plan or multi-option question) scroll inside the tray instead of pushing the chat away.
        .frame(maxHeight: maxTrayHeight)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var composer: some View {
        // Takes the width it's given: the model line is the one row that can't wrap, and
        // without this it would set the chat column's minimum (over 500 points with a few
        // presets), pushing the sidebar and inspector out of a narrow window.
        FlexibleWidth {
            ChatComposerPanel(
                session: session,
                composer: composerState,
                compact: compact,
                isMainChat: isMainChat,
                isAskingQuestion: isAskingQuestion,
                hasWaitingCard: waitingCard != nil,
                chatHeight: chatHeight,
                windowNumber: windowNumber,
                switchingChats: switchingChats,
                tileActive: tileActive,
                tileContext: tileContext,
                appearance: appearance,
                onSubmit: { now, queue, sendNext, bypassQueuePrompt, requiresActiveTile in
                    submit(now: now, queue: queue, sendNext: sendNext, bypassQueuePrompt: bypassQueuePrompt, requiresActiveTile: requiresActiveTile)
                },
                onAnnotatePending: { annotatingPending = $0 },
                onImportURL: { importOrReport($0) },
                modeMenu: { modeMenu.fixedSize() },
                currentModelPicker: { currentModelPicker },
                modelStatus: { modelStatus },
                waitingTray: { waitingTray }
            )
        }
    }

    private func recallDelayedPrompt() {
        guard let recalled = model.recallDelayedPrompt(for: session.id) else { return }
        composerState.draft = SendDelayPreference.combine(recalled.text, with: composerState.draft)
        if !recalled.attachments.isEmpty {
            composerState.attachments.insert(contentsOf: recalled.attachments, at: 0)
        }
        composerState.focused = true
    }

    private func submit() {
        let defaultsToQueue = session.isRunning && !composerState.draft.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("!")
        if defaultsToQueue {
            submit(now: false, queue: true, bypassQueuePrompt: true)
        } else {
            submit(now: false)
        }
    }

    /// `now`: ⌘↩ while the agent works stops it and sends this message right away.
    private func submit(now: Bool, queue: Bool = false, sendNext: Bool = false, bypassQueuePrompt: Bool = false, requiresActiveTile: Bool = true) {
        guard (!requiresActiveTile || tileActive), !isMainChat || (!switchingChats && model.selectedID == session.id) else { return }
        ActiveDraftEditors.commitAll()
        let delayedFiles = model.delayedPrompts[session.id]?.attachments ?? []
        let uploadUsage = Attachments.usage(delayedFiles + composerState.attachments)
        guard composerState.attachments.isEmpty || !uploadUsage.isOver else { return }
        pinVisibleStartIfNeeded()
        isNearBottom = true
        let canSend = !session.isRestartingThread && (composerState.attachments.isEmpty || !uploadUsage.isOver)
            && (!composerState.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !composerState.attachments.isEmpty)
        if !canSend {
            if now, model.delayedPrompts[session.id] != nil {
                model.flushDelayedPrompt(for: session, now: session.isRunning)
            }
            return
        }
        let trimmed = composerState.draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = composerState.draft
        let files = composerState.attachments
        composerState.draft = ""
        composerState.attachments = []
        composerState.attachError = nil
        if queue {
            let style = QueueAnimationPreference.style
            let event = QueueEnqueueEvent.make(
                text: text,
                attachmentCount: files.count,
                nextCount: session.queuedItems.count + 1,
                style: style
            )
            composerState.latestQueueEvent = event
            if style == .shimmerCheck {
                composerState.queueCheckTask?.cancel()
                withAnimation(.snappy(duration: 0.16)) { composerState.queueCheckFlash = true }
                let state = composerState
                composerState.queueCheckTask = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(650))
                    guard !Task.isCancelled else { return }
                    withAnimation(.easeOut(duration: 0.18)) { state.queueCheckFlash = false }
                }
            }
            session.enqueue(text, attachments: files, sendNext: sendNext)
        } else if !now, SendDelayPreference.isEnabled, !trimmed.hasPrefix("!") {
            model.stageDelayedPrompt(for: session, text: text, attachments: files, seconds: SendDelayPreference.seconds)
            composerState.focused = true
        } else if model.delayedPrompts[session.id] != nil {
            model.flushDelayedPrompt(for: session, appendingText: text, attachments: files, now: now && session.isRunning)
        } else if now {
            session.sendNow(text, attachments: files)
        } else {
            session.send(text, attachments: files)
        }
    }

    /// The thread's name, large, with its Studio or project and its agent's color.
    private var titleHeader: some View {
        let headerAgent = session.record.agentID.flatMap { aid in
            AgentModel.shared.agent(id: aid)
        }
        return HStack(alignment: .center, spacing: 10) {
            if let headerAgent {
                AgentAvatar(agent: headerAgent, size: 26)
            } else {
                Circle()
                    .fill(appearance.style.agentColor(for: session))
                    .frame(width: 10, height: 10)
            }
            if editingTitle {
                // Double-click the name to rename: Return saves, Esc cancels, clicking away saves.
                TextField("Session name", text: $titleDraft)
                    .textFieldStyle(.plain)
                    .font(.title2.weight(.semibold))
                    .focused($titleFieldFocused)
                    .onSubmit { commitTitle() }
                    .onExitCommand { endTitleEdit() }
                    .onChange(of: titleFieldFocused) { _, focused in if !focused && editingTitle { commitTitle() } }
                    .accessibilityIdentifier("chat-title-field")
            } else {
                Text(session.title)
                    .font(.title2.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    // AppKit catches the double-click: SwiftUI's double-tap never fired here in
                    // the app's window (it did in a bare test window).
                    .overlay(DoubleClickCatcher { beginTitleEdit() })
                    .accessibilityIdentifier("chat-title-header")
                    .accessibilityAction(named: "Rename") { beginTitleEdit() }
            }
            if let space = model.mainSpace(of: session) { MainThreadLabel(space: space.name) }
            if let place = titlePlace, place != session.title {
                Text(place)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            // Stop turn (moved to the top right of the session header, with live elapsed duration).
            if session.canStop {
                stopTurnHeaderButton
            }
            sessionBrowserButton
            if hasThreadSidebar {
                threadSidebarHeaderButton
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, 12)
        .padding(.bottom, 10)
        .overlay(alignment: .bottom) { Divider().opacity(0.6) }
        .help(editingTitle ? "" : session.title + " (double-click to rename)")
        // Another session opened in this view: drop an unfinished rename.
        .onChange(of: session.id) { _, _ in editingTitle = false }
    }

    private var stopTurnHeaderButton: some View {
        Button(action: requestStop) {
            HStack(spacing: 5) {
                Image(systemName: "stop.circle.fill")
                    .font(.system(size: 13.5, weight: .semibold))
                if session.isRunning, let started = session.record.turnStartedAt {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        Text(ChatSession.durationText(max(0, Int(context.date.timeIntervalSince(started)))))
                            .font(.caption2.weight(.semibold).monospacedDigit())
                    }
                } else {
                    Text("Stop")
                        .font(.caption2.weight(.semibold))
                }
            }
            .foregroundStyle(Color.primary)
            .padding(.horizontal, 8)
            .padding(.vertical, 3.5)
            .background(Capsule().fill(Color.primary.opacity(0.12)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 5 }
        .keyboardShortcut(tileActive ? KeyboardShortcut(".", modifiers: .command) : nil)
        .help("Stop turn (Esc or \u{2318}.)")
        .accessibilityLabel("Stop")
        .accessibilityIdentifier("stop-turn-header")
        // Esc stops the reply from anywhere in the chat. While the "/" menu is open,
        // Esc closes the menu instead; while renaming from the title, it cancels that.
        .background {
            StopEscapeShortcut(composer: composerState, enabled: tileActive && !editingTitle, action: requestStop)
        }
    }

    private func openSessionBrowserFullScreen() {
        dismissBrowserPiPImmediately()
        model.selectedID = session.id
        AgentBrowserClient.shared.selectSessionTab(session.id)
        model.showingAgentBrowser = true
        if !mainWindow { model.revealMainChatWindow?() }
    }

    private func dismissBrowserPiPImmediately() {
        browserPiPHideTask?.cancel()
        browserPiPHideTask = nil
        browserIconHovered = false
        browserPiPHovered = false
        showingBrowserPiP = false
    }

    private func scheduleHideBrowserPiP(delayMs: Int) {
        browserPiPHideTask?.cancel()
        browserPiPHideTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(delayMs))
            guard !Task.isCancelled, !browserIconHovered, !browserPiPHovered else { return }
            withAnimation(.snappy(duration: 0.18)) { showingBrowserPiP = false }
        }
    }

    private var sessionBrowserButton: some View {
        let client = AgentBrowserClient.shared
        let count = client.tabCount(forSession: session.id)
        let hasActiveTabs = count > 0
        return Button {
            openSessionBrowserFullScreen()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "globe")
                    .font(.system(size: 13.5, weight: hasActiveTabs ? .semibold : .regular))
                if hasActiveTabs {
                    Text("\(count)")
                        .font(.caption2.weight(.bold).monospacedDigit())
                }
            }
            .foregroundStyle(hasActiveTabs ? Color.primary : Color.secondary.opacity(showingBrowserPiP ? 0.85 : 0.45))
            .padding(.horizontal, hasActiveTabs ? 7 : 5)
            .padding(.vertical, 3.5)
            .background(
                Capsule().fill(
                    showingBrowserPiP
                        ? Color.primary.opacity(0.18)
                        : hasActiveTabs ? Color.primary.opacity(0.10) : Color.clear
                )
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            browserIconHovered = hovering
            if hovering {
                browserPiPHideTask?.cancel()
                guard !compact, tileContext == nil, !model.showingAgentBrowser else { return }
                if hasActiveTabs { client.selectSessionTab(session.id) }
                if !showingBrowserPiP {
                    withAnimation(.snappy(duration: 0.18)) { showingBrowserPiP = true }
                }
            } else {
                scheduleHideBrowserPiP(delayMs: 220)
            }
        }
        .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 5 }
        .help(hasActiveTabs
              ? "Hover to preview \(count) browser tab\(count == 1 ? "" : "s") for \(session.title) · click to open"
              : "Hover to preview Agent Browser · click to open")
        .accessibilityLabel(hasActiveTabs ? "Browser tabs (\(count))" : "Agent Browser preview")
        .accessibilityIdentifier("open-session-browser-tabs")
    }

    /// Toggles the right-hand thread shelf ("About this thread") directly from the session header.
    private var threadSidebarHeaderButton: some View {
        let isOpen = threadSidebarDocked || threadSidebarOverlay
        return Button(action: toggleThreadSidebar) {
            Image(systemName: "sidebar.right")
                .font(.system(size: 13.5, weight: isOpen ? .semibold : .regular))
                .foregroundStyle(isOpen ? Color.primary : Color.secondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 3.5)
                .background(
                    Capsule().fill(isOpen ? Color.primary.opacity(0.10) : Color.clear)
                )
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 5 }
        .help("About this thread: status, place, work, outputs, notes and tools (\u{2325}\u{2318}0)")
        .accessibilityLabel("About this thread")
        .accessibilityIdentifier("toggle-thread-sidebar")
    }

    private func beginTitleEdit() {
        titleDraft = session.title
        // The message box re-takes the keyboard on every update while it's focused (a working
        // chat updates constantly), which closed the rename at once: it stands down meanwhile.
        composerState.focused = false
        editingTitle = true
        // Once the field is in the window: asked for in the same update, focus went nowhere
        // (typing landed in the sidebar's search).
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { titleFieldFocused = true }
    }

    private func endTitleEdit() {
        editingTitle = false
        composerState.focused = true
    }

    private func commitTitle() {
        endTitleEdit()
        let name = titleDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != session.title else { return }
        session.setTitle(name)
        // As Rename Session… does: a project's row shows the project's name, so rename both.
        if session.record.projectFolder != nil { session.setProjectNickname(name) }
    }

    /// The Studio or project the thread belongs to, if any.
    private var titlePlace: String? {
        if let id = session.record.studioID, let studio = model.studio(id) { return studio.name }
        let project = session.projectName
        return project.isEmpty ? nil : project
    }

    private var archivedBanner: some View {
        HStack {
            Image(systemName: "archivebox")
            if let next = session.record.continuedIn, model.session(id: next) != nil {
                Text("This thread was started fresh. A new one took over.")
                Spacer()
                Button("Open the New Thread") { model.selectedID = next }
            } else {
                Text("This session is archived. Sending a message brings it back.")
                Spacer()
            }
            Button("Unarchive") { model.unarchive(session) }
        }
        .font(.callout)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Color.secondary.opacity(0.12))
    }

    private func claudeBanner(_ status: String) -> some View {
        HStack {
            Image(systemName: "exclamationmark.triangle.fill")
            Text(status).lineLimit(2)
            Spacer()
            Button("Retry") { Task { await ClaudeModels.shared.refresh(force: true) } }
            Button("Open Settings") { model.showingSettings = true }
        }
        .font(.callout)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(0.15))
    }

    private func openSelectedPreview() {
        guard let (url, destination) = selectedPreview else { return }
        selectedPreview = nil
        switch destination {
        case .agentBrowser:
            AgentBrowserClient.shared.open(BrowserLink(url: url.absoluteString), forSession: session.id)
            model.showingAgentBrowser = true
        case .chrome, .chromium, .safari:
            guard let application = destination.application else {
                previewOpenError = "That browser isn't installed on this Mac."
                return
            }
            NSWorkspace.shared.open([url], withApplicationAt: application, configuration: .init()) { _, error in
                if let error { Task { @MainActor in previewOpenError = error.localizedDescription } }
            }
        }
    }

    /// On screen: this chat owns the toolbar, its replies count as seen, and the switch can finish.
    private func becameShown() {
        attachToolbar()
        if Attention.shared.isWatching(session) { Attention.shared.markSeen(session.id) }
        if mainWindow { switchCoordinator?.didMount(session.id) }
    }

    private func attachToolbar() {
        guard tileContext == nil else { return }
        (windowToolbar ?? ownToolbar).attach(session, owner: toolbarOwner, issuesPanel: issuesPanel,
            showImages: { showingImages = true },
            toggleTerminal: { withAnimation(.smooth(duration: 0.25)) { showingTerminal.toggle() } },
            chooseProject: { chooseProject() })
    }

    private func chooseProject() {
        let start = session.record.projectFolder ?? session.record.codex?.folder
        guard let path = FolderPicker.choose(startingAt: start, message: "Choose the project folder for this session") else { return }
        if let owner = model.bind(session, to: path) {
            projectConflict = owner
        }
    }

    // MARK: - Model

    /// The current model or preset this chat uses, under the message box.
    @ViewBuilder
    private var modelStatus: some View {
        if compact { compactModelStatus } else { fullModelStatus }
    }

    private var currentModelPicker: some View {
        ModelPicker(session: session, selectionPill: true,
                    summary: modelSummary.full,
                    color: appearance.style.color(for: session),
                    details: session.record.bedrockModel.map { "Amazon Bedrock model \(BedrockModels.shared.displayName(for: $0)) (\(BedrockModels.region))" }
                        ?? session.record.openModel.map { "Open model \($0) on \(RemoteMachine.pc.name)'s graphics card, run by \(session.record.backend == .claude ? "Claude Code" : "Codex")" }
                        ?? modelSummary.full + (session.record.provider != session.record.backend ? " · Claude model via Codex" : ""),
                    openRequest: commands.modelPopoverRequests,
                    handlesKeyboardRequest: { handlesKeyboard })
    }

    private var compactModelStatus: some View { modelStatusRow(compact: true) }
    private var fullModelStatus: some View { modelStatusRow(compact: false) }

    private func modelStatusRow(compact: Bool) -> some View {
        ComposerStatusLayout {
            HStack(spacing: 14) {
                modeMenu.fixedSize()
                UsageMeter(compact: compact, session: session,
                           color: appearance.style.agentColor(for: session)).fixedSize()
                GeminiMediaMeter(compact: compact, session: session,
                                 color: appearance.style.agentColor(for: session),
                                 canFork: model.canFork(session),
                                 onFork: { model.fork(session) }).fixedSize()
            }
            currentModelPicker
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    /// How much the active agent may do without asking. Changes apply right away.
    private var modeMenu: some View {
        ModePicker(
            modes: session.record.isReadOnlySidechat ? [session.mode] : PermissionModes.modes(for: session.record.backend),
            current: session.mode,
            // Named as New Chat and Session Settings name it, on the phone too.
            header: "Permissions",
            showsIcons: session.record.backend == .codex,
            readOnlyLocked: session.record.isReadOnlySidechat,
            openRequest: commands.modePopoverRequests,
            handlesKeyboardRequest: { handlesKeyboard },
            onSelect: session.setMode
        )
    }
    /// The current agent, model, and effort: a full form, and a short one for narrow windows.
    /// A chat on the PC says so, and an open model replaces the agent's own.
    private var modelSummary: (full: String, short: String) {
        let place = session.runMachine.map { " \u{00B7} \($0.name)" } ?? ""
        if let bedrock = session.record.bedrockModel {
            let name = BedrockModels.shared.displayName(for: bedrock)
            let label = "Bedrock \u{00B7} \(name)"
            return (label, name)
        }
        if let open = session.record.openModel {
            // Always on the PC's graphics card, wherever the agent itself runs.
            let pc = " \u{00B7} \(RemoteMachine.pc.name)"
            return (open + pc, open + pc)
        }
        let summary = agentModelSummary
        return (summary.full + place, summary.short + place)
    }

    private var agentModelSummary: (full: String, short: String) {
        if session.record.backend == .codex, let codex = session.record.codex {
            let models = CodexAppServer.shared.models
            let current = models.first { $0.model == codex.model }
            // With no pick, show what Codex will actually use.
            let resolved = current ?? models.first(where: \.isDefault)
            let name = resolved.map { CodexModelCatalog.name($0.model, models: models) } ?? codex.model.map { CodexModelCatalog.name($0, models: models) } ?? "Codex default"
            let effort = codex.effort ?? resolved?.defaultEffort
            // One format on every chip, the phone's too: "GPT-6.1-Sol · Medium".
            let chip = name + (effort.map { " \u{00B7} \(Self.effortLabel($0))" } ?? "")
            return (chip, chip)
        }
        if session.record.backend == .gemini {
            // "Gemini 3.1 Pro · High": Gemini's own model, never the Claude one the chat had before.
            let gemini = session.record.gemini
            let name = GeminiModels.shared.name(gemini?.model)
            let chip = name + " \u{00B7} " + (gemini?.effort.map { Self.effortLabel($0) } ?? "Default effort")
            return (chip, chip)
        }
        let catalog = ClaudeModels.shared
        let current = catalog.info(session.record.model)
        // "Default" points at a real model; name that one rather than the alias.
        let target = current.value == "default"
            ? catalog.models.first { $0.value != "default" && $0.resolvedModel == current.resolvedModel }?.fullName
            : nil
        // Its full name ("Opus 5.5"), in one format on every chip, the phone's too: "Opus 5.5 · Medium".
        let name = target ?? current.fullName
        guard !current.efforts.isEmpty else { return (name, name) }
        let chip = name + " \u{00B7} " + (session.record.effort.isEmpty ? "Default effort" : Self.effortLabel(session.record.effort))
        return (chip, chip)
    }

    static func effortLabel(_ effort: String) -> String { EffortNames.label(effort) }

    private func codexBanner(_ status: String) -> some View {
        HStack {
            Image(systemName: "exclamationmark.triangle.fill")
            Text(status).lineLimit(2)
            Spacer()
            Button("Open Settings") { model.showingSettings = true }
        }
        .font(.callout)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(0.15))
    }
}

private struct EmptyChatView: View {
    let session: ChatSession
    let onPick: (String) -> Void

    private var suggestions: [String] {
        let isProject = session.record.projectFolder != nil || session.record.worktreeOf != nil || session.record.sidechatProjectFolder != nil || session.record.convertedProjectFolder != nil
        let project = isProject ? (session.projectName.isEmpty ? URL(fileURLWithPath: session.workingFolder).lastPathComponent : session.projectName) : nil
        return StarterPrompts.suggestions(project: project, studio: session.studio?.name, backend: session.record.backend)
    }

    var body: some View {
        VStack(spacing: 18) {
            Image(session.record.backend.iconName).resizable().scaledToFit().frame(width: 14, height: 14)
                .font(.system(size: 40))
                .foregroundStyle(.primary)
            Text("What's on your mind?")
                .font(.title2.weight(.semibold))

            AgentSwitch(selection: session.record.backend, onSelect: session.setBackend)

            if session.record.boundFolder == nil, session.record.backend == .codex, let codex = session.record.codex {
                Button {
                    if let path = FolderPicker.choose(startingAt: codex.folder) { session.setCodexFolder(path) }
                } label: {
                    Label(codex.folder.replacingOccurrences(of: NSHomeDirectory(), with: "~"), systemImage: "folder")
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .buttonStyle(.link)
                .help("The folder Codex can see. Click to change.")
            }

            VStack(spacing: 8) {
                ForEach(suggestions, id: \.self) { suggestion in
                    Button { onPick(suggestion) } label: {
                        Text(suggestion)
                            .frame(maxWidth: 420, alignment: .leading)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 9)
                            .background(RoundedRectangle(cornerRadius: 10).fill(.quaternary.opacity(0.6)))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .frame(maxWidth: .infinity)
    }
}

/// Turns a link with no scheme into the file it names: absolute, "~/…", or relative to the
/// chat's folder, dropping a trailing ":line" or ":line:column" when that's what was added.
enum FileLink {
    static func resolve(_ url: URL, in folder: String) -> URL? {
        guard url.scheme == nil || url.scheme == "file" else { return nil }
        var path = url.scheme == "file" ? url.path : (url.path.removingPercentEncoding ?? url.path)
        guard !path.isEmpty else { return nil }
        path = (path as NSString).expandingTildeInPath
        if !path.hasPrefix("/") { path = (folder as NSString).appendingPathComponent(path) }
        let fm = FileManager.default
        if !fm.fileExists(atPath: path), let range = path.range(of: #":\d+(:\d+)?$"#, options: .regularExpression),
           fm.fileExists(atPath: String(path[..<range.lowerBound])) {
            path = String(path[..<range.lowerBound])
        }
        return URL(fileURLWithPath: path)
    }
}

enum FolderPicker {
    @MainActor
    static func choose(startingAt path: String?, message: String = "Choose the folder Codex can work in") -> String? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        panel.message = message
        // "New Folder" in the panel, for making a folder on the spot.
        panel.canCreateDirectories = true
        if let path { panel.directoryURL = URL(fileURLWithPath: path) }
        return panel.runModal() == .OK ? panel.url?.path : nil
    }
}
private struct ComposerStatusLayout: Layout {
    private let gap: CGFloat = 10
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard subviews.count == 2 else { return .zero }
        let left = subviews[0].sizeThatFits(.unspecified)
        let naturalRight = subviews[1].sizeThatFits(.unspecified)
        let width = proposal.width ?? (left.width + gap + naturalRight.width)
        let right = subviews[1].sizeThatFits(.init(width: min(width, naturalRight.width), height: nil))
        let wrapped = left.width + gap + right.width > width
        return CGSize(width: width, height: wrapped ? left.height + gap + right.height : max(left.height, right.height))
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 2 else { return }
        let left = subviews[0].sizeThatFits(.unspecified)
        let naturalRight = subviews[1].sizeThatFits(.unspecified)
        let right = subviews[1].sizeThatFits(.init(width: min(bounds.width, naturalRight.width), height: nil))
        let wrapped = left.width + gap + right.width > bounds.width
        let rowHeight = wrapped ? left.height : max(left.height, right.height)
        subviews[0].place(at: CGPoint(x: bounds.minX, y: bounds.minY + rowHeight / 2), anchor: .leading, proposal: .init(left))
        subviews[1].place(at: CGPoint(x: bounds.maxX, y: bounds.minY + (wrapped ? rowHeight + gap : rowHeight / 2)),
                          anchor: wrapped ? .topTrailing : .trailing, proposal: .init(right))
    }
}


private struct TranscriptScrollTracker: ViewModifier {
    @Binding var isNearBottom: Bool
    let onUserScroll: () -> Void

    func body(content: Content) -> some View {
        if #available(macOS 15.0, *) {
            content
                .onScrollGeometryChange(for: Bool.self) { geo in
                    geo.contentSize.height <= geo.visibleRect.height + 40
                        || geo.visibleRect.maxY >= geo.contentSize.height - 140
                } action: { _, near in
                    if isNearBottom != near { isNearBottom = near }
                }
                .onScrollPhaseChange { _, newPhase in
                    if newPhase == .interacting { onUserScroll() }
                }
        } else {
            content
        }
    }
}

/// Isolated observable state for the chat composer so typing, modifier holds (`⌘`/`⇧⌘`),
/// focus transitions, slash-command navigation, and attachment edits only re-render
/// `ChatComposerPanel` instead of rebuilding `ChatView.body` and every visible `ItemView`.
@MainActor @Observable
private final class ChatComposerState {
    var draft: String
    var attachments: [Attachment]
    var focused = false
    var commandHeld = false
    var shiftCommandHeld = false
    var dismissedCommandDraft: String?
    var commandIndex = 0
    var attachError: String?
    var latestQueueEvent: QueueEnqueueEvent?
    var queueCheckFlash = false
    var showingCommandMenu = false
    @ObservationIgnored var queueCheckTask: Task<Void, Never>?
    @ObservationIgnored var pasteMonitor: Any?
    @ObservationIgnored var flagsMonitor: Any?

    init(draft: String, attachments: [Attachment]) {
        self.draft = draft
        self.attachments = attachments
    }
}

private struct ChatComposerPanel<ModeMenu: View, ModelPicker: View, ModelStatus: View, WaitingTray: View>: View {
    @Environment(AppModel.self) private var model
    @AppStorage(VoiceMode.enabledKey) private var voiceEnabled = false
    let session: ChatSession
    @Bindable var composer: ChatComposerState
    let compact: Bool
    let isMainChat: Bool
    let isAskingQuestion: Bool
    let hasWaitingCard: Bool
    let chatHeight: CGFloat
    let windowNumber: Int?
    let switchingChats: Bool
    let tileActive: Bool
    let tileContext: CommandCenterTileContext?
    let appearance: ReaderStyleSettings
    let onSubmit: (_ now: Bool, _ queue: Bool, _ sendNext: Bool, _ bypassQueuePrompt: Bool, _ requiresActiveTile: Bool) -> Void
    let onAnnotatePending: (Attachment) -> Void
    let onImportURL: (URL) -> Attachment?
    @ViewBuilder let modeMenu: () -> ModeMenu
    @ViewBuilder let currentModelPicker: () -> ModelPicker
    @ViewBuilder let modelStatus: () -> ModelStatus
    @ViewBuilder let waitingTray: () -> WaitingTray

    private static var composerControlHeight: CGFloat { 24 }
    private static var composerTextLeading: CGFloat { 0 }

    private var availableCommands: [SlashCommand] { session.availableSlashCommands }

    private var commandMatches: [SlashCommand] {
        guard composer.draft.hasPrefix("/"),
              !composer.draft.contains(where: \.isWhitespace),
              composer.draft != composer.dismissedCommandDraft else { return [] }
        return Array(SlashCommand.matches(String(composer.draft.dropFirst()), in: availableCommands).prefix(8))
    }

    private var delayedFiles: [Attachment] { model.delayedPrompts[session.id]?.attachments ?? [] }

    private var uploadUsage: PromptUpload {
        Attachments.usage(delayedFiles + composer.attachments)
    }

    private var canSend: Bool {
        !session.isRestartingThread
            && (composer.attachments.isEmpty || !uploadUsage.isOver)
            && (!composer.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !composer.attachments.isEmpty)
    }

    private var canQueue: Bool {
        canSend && !composer.draft.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("!")
    }

    private var defaultsToQueue: Bool {
        session.isRunning && !composer.draft.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("!")
    }

    private var nextSteps: [String] { session.isRunning ? [] : NextSteps.shared.suggestions(for: session) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if session.hasBackgroundWork {
                BackgroundWorkBar(session: session, color: appearance.style.agentColor(for: session))
                    .padding(.leading, isAskingQuestion ? 0 : Self.composerTextLeading)
            }
            if hasWaitingCard { waitingTray() }
            if RuntimeOutbox.shared.status(session.id) != nil {
                PendingSaveLabel(session: session)
                    .padding(.leading, isAskingQuestion ? 0 : Self.composerTextLeading)
            }
            if !isAskingQuestion {
                if !commandMatches.isEmpty { commandMenu }
                if composer.draft.hasPrefix("!") {
                    Label("Runs in your shell in \((session.workingFolder as NSString).abbreviatingWithTildeInPath). The output goes to \(session.record.backend.label) with your next message.",
                          systemImage: "terminal")
                        .font(.caption).foregroundStyle(.secondary)
                        .padding(.leading, Self.composerTextLeading)
                }
                if !composer.attachments.isEmpty {
                    attachmentTray
                    PromptUploadMeter(usage: uploadUsage, accent: appearance.style.agentColor(for: session),
                                      includesDelayed: !delayedFiles.isEmpty)
                }
                if !nextSteps.isEmpty && !session.isRunning { nextStepsRow }
                if let attachError = composer.attachError {
                    Label(attachError, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
                }
                if let media = session.geminiMediaBudget, media.isFull {
                    geminiMediaFullBanner(media)
                }
                composerRow
            } else {
                modelStatus()
            }
        }
        .padding(.horizontal, compact ? 16 : 20)
        .padding(.vertical, compact ? 10 : 12)
        .frame(maxWidth: appearance.style.contentWidth + 40)
        .frame(maxWidth: .infinity)
        .background(Theme.currentBackground.map { AnyShapeStyle($0) } ?? AnyShapeStyle(.bar))
        .onAppear {
            composer.focused = !switchingChats && tileActive && !isAskingQuestion
            installPasteMonitor()
            installFlagsMonitor()
        }
        .onChange(of: switchingChats) { _, switching in composer.focused = !switching && tileActive && !isAskingQuestion }
        .onChange(of: isAskingQuestion) { _, asking in if asking { composer.focused = false } }
        .onChange(of: tileActive) { _, active in if !active { composer.focused = false } }
        .onChange(of: composer.focused) { _, focused in if focused { tileContext?.activate() } }
        .onChange(of: composer.draft) { _, text in
            session.draft = text
            let hasMenu = !commandMatches.isEmpty
            if composer.showingCommandMenu != hasMenu { composer.showingCommandMenu = hasMenu }
        }
        .onChange(of: composer.dismissedCommandDraft) { _, _ in
            let hasMenu = !commandMatches.isEmpty
            if composer.showingCommandMenu != hasMenu { composer.showingCommandMenu = hasMenu }
        }
        .onChange(of: composer.attachments) { _, files in session.draftAttachments = files }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
            if composer.commandHeld { composer.commandHeld = false }
            if composer.shiftCommandHeld { composer.shiftCommandHeld = false }
        }
        .onDisappear {
            if tileContext != nil { session.draft = composer.draft; session.draftAttachments = composer.attachments }
            if let pasteMonitor = composer.pasteMonitor { NSEvent.removeMonitor(pasteMonitor) }
            composer.pasteMonitor = nil
            if let flagsMonitor = composer.flagsMonitor { NSEvent.removeMonitor(flagsMonitor) }
            composer.flagsMonitor = nil
            composer.commandHeld = false
            composer.shiftCommandHeld = false
        }
    }

    private func installPasteMonitor() {
        guard composer.pasteMonitor == nil else { return }
        composer.pasteMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
                  event.charactersIgnoringModifiers == "v",
                  event.window?.isKeyWindow == true, event.window?.windowNumber == windowNumber, composer.focused, tileActive,
                  let pasted = Attachments.fromPasteboard() else { return event }
            composer.attachError = nil
            composer.attachments += pasted
            composer.focused = true
            return nil
        }
    }

    private func installFlagsMonitor() {
        guard composer.flagsMonitor == nil else { return }
        composer.flagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { event in
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let cmd = flags.contains(.command)
            let shiftCmd = cmd && flags.contains(.shift)
            if composer.commandHeld != cmd { composer.commandHeld = cmd }
            if composer.shiftCommandHeld != shiftCmd { composer.shiftCommandHeld = shiftCmd }
            return event
        }
    }

    private func startDictation() {
        composer.focused = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            let start = Selector(("startDictation:"))
            func find(_ menu: NSMenu?) -> NSMenuItem? {
                for item in menu?.items ?? [] {
                    if item.action == start { return item }
                    if let found = find(item.submenu) { return found }
                }
                return nil
            }
            if let item = find(NSApp.mainMenu), let action = item.action {
                NSApp.sendAction(action, to: item.target, from: item)
            } else {
                NSApp.sendAction(start, to: nil, from: nil)
            }
        }
    }

    private func chooseFiles() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Attach"
        guard panel.runModal() == .OK else { return }
        let added = panel.urls.compactMap(onImportURL)
        if !added.isEmpty {
            composer.attachError = nil
            composer.attachments += added
            composer.focused = true
        }
    }

    private var attachmentTray: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(composer.attachments) { attachment in
                    let canAnnotate = attachment.kind == .image || attachment.isPDF
                    AttachmentChip(
                        attachment: attachment,
                        onAnnotate: canAnnotate ? { onAnnotatePending(attachment) } : nil,
                        onRemove: {
                            composer.attachments.removeAll { $0.id == attachment.id }
                            Attachments.remove([attachment])
                        }
                    )
                }
            }
            .padding(.vertical, 2)
        }
    }

    private func geminiMediaFullBanner(_ media: GeminiMediaBudget) -> some View {
        let canFork = model.canFork(session)
        return HStack(spacing: 10) {
            Image(systemName: "photo.badge.exclamationmark")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.red)
            VStack(alignment: .leading, spacing: 1) {
                Text("Gemini media limit full (\(media.label))")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                Text(session.isRunning
                     ? "Wait for the current reply to finish, then clear media."
                     : "Clear media to continue in this thread at 0 / 24 MB (keeps your transcript).")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            if !session.isRunning {
                HStack(spacing: 6) {
                    if canFork {
                        Button { model.fork(session) } label: {
                            Label("Fork", systemImage: "arrow.triangle.branch")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .accessibilityIdentifier("gemini-media-fork")
                    }
                    Button { session.clearGeminiMedia() } label: {
                        Label("Clear Media", systemImage: "eraser")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .controlSize(.small)
                    .accessibilityIdentifier("gemini-media-clear")
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.red.opacity(0.10)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.red.opacity(0.28)))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("gemini-media-full-banner")
    }

    private var commandMenu: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(commandMatches.enumerated()), id: \.element.id) { index, command in
                Button { complete(command) } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("/" + command.name).font(.callout.weight(.semibold)).lineLimit(1)
                        if let hint = command.argumentHint {
                            Text(hint).font(.caption).foregroundStyle(.tertiary).lineLimit(1)
                        }
                        Text(command.description).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(RoundedRectangle(cornerRadius: 6).fill(index == composer.commandIndex ? Color.highlight.opacity(0.18) : .clear))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(4)
        .background(RoundedRectangle(cornerRadius: 10).fill(.background))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.separator))
        .padding(.leading, Self.composerTextLeading)
    }

    private func moveCommandSelection(_ offset: Int) -> KeyPress.Result {
        let count = commandMatches.count
        guard count > 0 else { return .ignored }
        composer.commandIndex = (composer.commandIndex + offset + count) % count
        return .handled
    }

    private func completeCommand() -> KeyPress.Result {
        let matches = commandMatches
        guard !matches.isEmpty else { return .ignored }
        complete(matches[min(composer.commandIndex, matches.count - 1)])
        return .handled
    }

    private func complete(_ command: SlashCommand) {
        composer.draft = "/\(command.name) "
        composer.focused = true
    }

    private func pickNextStep(_ number: Int) -> Bool {
        let steps = nextSteps
        guard composer.draft.isEmpty, steps.indices.contains(number - 1) else { return false }
        composer.draft = steps[number - 1]
        composer.focused = true
        return true
    }

    private func recallDelayedPrompt() {
        guard let recalled = model.recallDelayedPrompt(for: session.id) else { return }
        composer.draft = SendDelayPreference.combine(recalled.text, with: composer.draft)
        if !recalled.attachments.isEmpty {
            composer.attachments.insert(contentsOf: recalled.attachments, at: 0)
        }
        composer.focused = true
    }

    private func recallQueuedItem(_ item: DisplayItem) {
        composer.draft = SendDelayPreference.combine(item.text, with: composer.draft)
        if let files = item.attachments, !files.isEmpty {
            composer.attachments.insert(contentsOf: files, at: 0)
        }
        session.removeQueued(item.id)
        composer.focused = true
    }

    private func submitDefault() {
        if defaultsToQueue {
            onSubmit(false, true, false, true, true)
        } else {
            onSubmit(false, false, false, false, true)
        }
    }

    private var composerRow: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !session.queuedItems.isEmpty {
                QueuedMessagesTray(
                    items: session.queuedItems,
                    isRunning: session.isRunning,
                    autoResume: session.autoResumeQueued,
                    autoResumePausedReason: session.autoResumePausedReason,
                    accent: appearance.style.queuedColor,
                    sendColor: appearance.style.agentColor(for: session),
                    maxHeight: chatHeight > 0 ? max(180, chatHeight - 220) : 520,
                    onToggleAutoResume: { session.setAutoResumeQueued($0) },
                    onSelectAllAutoSend: { session.setAllQueuedAutoSend($0) },
                    onReorder: { session.reorderQueued($0) },
                    onSend: {
                        ActiveDraftEditors.commitAll()
                        session.sendQueuedNow($0)
                    },
                    onSendNext: { session.toggleSendNext($0) },
                    onSendAll: {
                        ActiveDraftEditors.commitAll()
                        session.sendAllQueued()
                    },
                    onEdit: { recallQueuedItem($0) },
                    onRemove: { session.removeQueued($0) },
                    onClearAll: { session.clearAllQueued() },
                    embedded: true,
                    latestEnqueue: composer.latestQueueEvent
                )
                .id("queued-tray")
                Divider().opacity(0.55)
            }
            VStack(alignment: .leading, spacing: 8) {
                ComposerBox(text: $composer.draft,
                        placeholder: model.delayedPrompts[session.id] != nil
                            ? "Add to pending prompt\u{2026}"
                            : session.isRunning ? "Queue a message while it works\u{2026}"
                            : nextSteps.first.map { "\($0)  \u{21E5}" } ?? "Message \(session.record.backend.label)",
                        isFocused: $composer.focused,
                        maxHeight: max(8 * 20, chatHeight * 0.45),
                        onKey: { key, modifiers in
                            switch key {
                            case .return:
                                if modifiers.contains(.command), modifiers.contains(.shift) {
                                    if canQueue { onSubmit(false, true, false, false, true) }
                                    return true
                                }
                                if modifiers.contains(.command) {
                                    if defaultsToQueue, canSend {
                                        onSubmit(false, false, false, true, true)
                                        return true
                                    }
                                    if session.isRunning || model.delayedPrompts[session.id] != nil {
                                        onSubmit(true, false, false, false, true); return true
                                    }
                                }
                                return completeCommand() == .handled
                            case .up:
                                if moveCommandSelection(-1) == .handled { return true }
                                if composer.draft.isEmpty, model.delayedPrompts[session.id] != nil { recallDelayedPrompt(); return true }
                                return false
                            case .down: return moveCommandSelection(1) == .handled
                            case .tab:
                                if completeCommand() == .handled { return true }
                                return pickNextStep(1)
                            case .digit(let number):
                                if number == 0, !nextSteps.isEmpty { NextSteps.shared.dismiss(session); return true }
                                return pickNextStep(number)
                            case .escape:
                                if !commandMatches.isEmpty { composer.dismissedCommandDraft = composer.draft; return true }
                                if model.delayedPrompts[session.id] != nil { recallDelayedPrompt(); return true }
                                return false
                            }
                        },
                        onSubmit: submitDefault)
                .onChange(of: composer.draft) { composer.commandIndex = 0 }
                .frame(minHeight: Self.composerControlHeight)
                .padding(.horizontal, 14)
                .padding(.top, 11)

                ComposerStatusLayout {
                    HStack(spacing: 10) {
                        Button(action: chooseFiles) {
                            Image(systemName: "plus")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(.primary)
                                .frame(width: 26, height: 26)
                                .background(Circle().fill(Color.primary.opacity(0.09)))
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .help("Attach files or images. You can also paste or drag them in.")
                        .accessibilityLabel("Attach Files")

                        modeMenu()
                        UsageMeter(compact: compact, session: session,
                                   color: appearance.style.agentColor(for: session)).fixedSize()
                        GeminiMediaMeter(compact: compact, session: session,
                                         color: appearance.style.agentColor(for: session),
                                         canFork: model.canFork(session),
                                         onFork: { model.fork(session) }).fixedSize()
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)

                    HStack(spacing: 8) {
                        currentModelPicker()
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        if voiceEnabled {
                            HoldToTalkButton(chat: session.id, draft: $composer.draft, problem: $composer.attachError,
                                             dictate: startDictation, finished: { composer.focused = true })
                        } else {
                            Button(action: startDictation) {
                                Image(systemName: "mic")
                                    .font(.system(size: 12.5, weight: .medium))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 26, height: 26)
                                    .background(Circle().fill(Color.primary.opacity(0.07)))
                                    .contentShape(Circle())
                            }
                            .buttonStyle(.plain)
                            .help("Dictate with Apple Dictation (or press Fn twice)")
                            .accessibilityLabel("Dictate")
                        }

                        composerActionButtons
                    }
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 8)
            }
        }
        .background(.background)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
            .strokeBorder(appearance.style.agentColor(for: session).opacity(composer.focused ? 0.8 : 0.45),
                          lineWidth: composer.focused ? 1.5 : 1))
        .animation(.easeOut(duration: 0.15), value: session.record.backend)
        .overlay(QueueComposerFeedbackOverlay(event: composer.latestQueueEvent, accent: appearance.style.agentColor(for: session)))
    }

    @ViewBuilder
    private var composerActionButtons: some View {
        let accent = appearance.style.agentColor(for: session)
        if defaultsToQueue {
            let sendOnClick = composer.commandHeld
            Button {
                tileContext?.activate()
                onSubmit(false, true, true, true, false)
            } label: {
                Image(systemName: "arrow.turn.down.right")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(canQueue ? Color.primary.opacity(0.85) : Color.secondary)
                    .frame(width: 26, height: 26)
                    .background(Circle().fill(Color.primary.opacity(canQueue ? 0.14 : 0.09)))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(!canQueue)
            .accessibilityLabel("Send Next")
            .accessibilityIdentifier("sendNextComposerMessage")
            .help("Send next as soon as this turn finishes")

            Button {
                tileContext?.activate()
                let heldNow = composer.commandHeld || NSEvent.modifierFlags.contains(.command)
                if heldNow {
                    onSubmit(false, false, false, true, false)
                } else {
                    onSubmit(false, true, false, true, false)
                }
            } label: {
                let active = sendOnClick ? canSend : canQueue
                let showCheck = !sendOnClick && composer.queueCheckFlash
                let fill = showCheck ? Color.green : accent
                Image(systemName: showCheck ? "checkmark" : (sendOnClick ? "arrow.up" : "clock.fill"))
                    .font(.system(size: 12.5, weight: .bold))
                    .foregroundStyle((active || showCheck) ? Color.white : Color.secondary)
                    .frame(width: 26, height: 26)
                    .background(Circle().fill((active || showCheck) ? fill : Color.primary.opacity(0.09)))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(sendOnClick ? !canSend : !canQueue)
            .accessibilityLabel(sendOnClick ? "Send" : "Queue")
            .accessibilityIdentifier(sendOnClick ? "sendComposerMessage" : "queueComposerMessage")
            .help(sendOnClick
                  ? "Send now with timer (\u{2318}\u{21A9})"
                  : "Queue message (\u{21A9}) — hold \u{2318} or press \u{2318}\u{21A9} to send instead (with timer)")
        } else {
            let queueIsPrimary = composer.shiftCommandHeld
            Button {
                tileContext?.activate()
                onSubmit(false, true, false, false, false)
            } label: {
                let highlight = queueIsPrimary && canQueue
                let showCheck = composer.queueCheckFlash
                Image(systemName: showCheck ? "checkmark" : "clock.fill")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle((highlight || showCheck) ? Color.white : canQueue ? Color.primary.opacity(0.85) : Color.secondary)
                    .frame(width: 26, height: 26)
                    .background(Circle().fill(showCheck ? Color.green : highlight ? accent : Color.primary.opacity(canQueue ? 0.14 : 0.09)))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(!canQueue)
            .accessibilityLabel("Queue")
            .accessibilityIdentifier("queueComposerMessage")
            .help("Queue message instead of sending (\u{21E7}\u{2318}\u{21A9})")

            Button {
                tileContext?.activate()
                onSubmit(false, false, false, false, false)
            } label: {
                let highlight = !queueIsPrimary && canSend
                Image(systemName: "arrow.up")
                    .font(.system(size: 12.5, weight: .bold))
                    .foregroundStyle(highlight ? Color.white : canSend ? Color.primary.opacity(0.85) : Color.secondary)
                    .frame(width: 26, height: 26)
                    .background(Circle().fill(highlight ? accent : Color.primary.opacity(canSend ? 0.14 : 0.09)))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(!canSend)
            .accessibilityLabel("Send")
            .help(session.isRunning ? "Add to the current reply (\u{21A9}), \u{21E7}\u{2318}\u{21A9} to queue, or \u{2318}\u{21A9} to stop and send now" : "Send (\u{21A9}) — \u{21E7}\u{2318}\u{21A9} to queue")
        }
    }

    private var nextStepsRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Next").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Button { NextSteps.shared.dismiss(session) } label: {
                    Image(systemName: "xmark").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Dismiss (0 from an empty box)")
                .accessibilityLabel("Dismiss suggestions")
            }
            ForEach(Array(nextSteps.enumerated()), id: \.offset) { index, step in
                Button {
                    composer.draft = step
                    composer.focused = true
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("\(index + 1)").font(.caption2.monospacedDigit().weight(.bold))
                            .foregroundStyle(.secondary)
                            .frame(width: 16, height: 16)
                            .background(Circle().fill(Color.primary.opacity(0.08)))
                            .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4 }
                        Text(step).font(.callout)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 8).padding(.vertical, 5)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.05)))
                    .contentShape(RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
                .help("Puts it in the box to edit (\(index + 1) from an empty box\(index == 0 ? ", or Tab" : "")). Nothing is sent until you send it.")
            }
        }
        .padding(.leading, Self.composerTextLeading)
        .transition(.opacity)
    }
}

/// Leaf view so `ChatView.body` doesn't observe `composer.draft` for the Esc stop shortcut.
private struct StopEscapeShortcut: View {
    let composer: ChatComposerState
    let enabled: Bool
    let action: () -> Void

    var body: some View {
        if !composer.showingCommandMenu {
            Button("Stop", action: action)
                .keyboardShortcut(enabled ? KeyboardShortcut(.escape, modifiers: []) : nil)
                .opacity(0)
                .accessibilityHidden(true)
        }
    }
}

/// A double-click on whatever it covers runs `action`; single clicks do nothing.
