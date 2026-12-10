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
    /// The message box's text and attachments. Typing stays in this view; each change is
    /// copied to the chat (ChatSession.draft), so it's still there after looking at another
    /// chat. Binding the field to the chat itself redrew the whole chat on every keystroke,
    /// which garbled wrapped lines.
    @State private var draft: String
    @State private var attachments: [Attachment]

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
        attachments += insertion.attachments.filter { !attachments.contains($0) }
        let text = insertion.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty { draft = draft.isEmpty ? text + "\n\n" : draft + "\n\n" + text + "\n\n" }
        composerFocused = true
    }

    init(session: ChatSession, sidebar: AnyView? = nil, standaloneWindow: Bool = false, mainWindow: Bool = false) {
        self.standaloneWindow = standaloneWindow
        self.sidebar = sidebar
        self.mainWindow = mainWindow
        self.session = session
        _draft = State(initialValue: session.draft)
        _attachments = State(initialValue: session.draftAttachments)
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
            if session.isSidequest { SidequestBanner(session: session) }
            // A work thread says whom it works for; a front thread shows one-tap pills for its open work threads.
            if session.isWorkThread { WorkThreadBanner(session: session) }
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
    @State private var attachError: String?
    /// Shown when submitting a new prompt while a queue already exists, letting the user choose Do Now vs Add to Queue.
    @State private var confirmingQueueChoice = false
    @State private var isDropTargeted = false
    @State private var pasteMonitor: Any?
    @State private var flagsMonitor: Any?
    @State private var commandHeld = false
    @State private var shiftCommandHeld = false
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
    @State private var commandIndex = 0
    /// The draft at which the user pressed Esc on the "/" menu, so it stays closed for that text.
    @State private var dismissedCommandDraft: String?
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
    /// Token invalidating older delayed scroll-to-turn retries when the user clicks again.
    @State private var scrollJumpToken = UUID()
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
    @State private var composerFocused = false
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
        }
        .onChange(of: model.showingAgentBrowser) { _, open in
            if open { dismissBrowserPiPImmediately() }
        }
        .onDisappear {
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
            if let scheme = url.scheme?.lowercased(),
               (scheme == "chatterbox" || scheme == Flavor.current.urlScheme),
               url.host?.lowercased() == "browser" {
                if let target = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                    .queryItems?.first(where: { $0.name == "url" })?.value, !target.isEmpty {
                    AgentBrowserClient.shared.openURL(target, forSession: session.id)
                } else {
                    AgentBrowserClient.shared.selectSessionTab(session.id)
                }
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
        .onAppear {
            composerFocused = !switchingChats && tileActive && !isAskingQuestion
            installPasteMonitor()
        }
        .onChange(of: switchingChats) { _, switching in composerFocused = !switching && tileActive && !isAskingQuestion }
        .onChange(of: isAskingQuestion) { _, asking in if asking { composerFocused = false } }
        .onChange(of: tileActive) { _, active in if !active { composerFocused = false } }
        .onChange(of: composerFocused) { _, focused in if focused { tileContext?.activate() } }
        .onChange(of: draft) { _, text in session.draft = text }
        .onChange(of: attachments) { _, files in session.draftAttachments = files }
        // Feedback (and anything else) can drop text and files into this message box.
        .onChange(of: model.composerInsertion) { _, _ in takeInsertion() }
        .onAppear {
            takeInsertion()
            installFlagsMonitor()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
            if commandHeld { commandHeld = false }
            if shiftCommandHeld { shiftCommandHeld = false }
        }
        .onDisappear {
            if tileContext != nil { session.draft = draft; session.draftAttachments = attachments }
            if let pasteMonitor { NSEvent.removeMonitor(pasteMonitor) }
            pasteMonitor = nil
            if let flagsMonitor { NSEvent.removeMonitor(flagsMonitor) }
            flagsMonitor = nil
            commandHeld = false
            shiftCommandHeld = false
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
                             onAdd: { urls in add(urls.compactMap(importOrReport)); composerFocused = true })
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

    /// ⌘V with an image or copied files on the pasteboard attaches them instead of pasting text.
    private func installPasteMonitor() {
        guard pasteMonitor == nil else { return }
        pasteMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
                  event.charactersIgnoringModifiers == "v",
                  event.window?.isKeyWindow == true, event.window?.windowNumber == windowNumber, composerFocused, tileActive,
                  let pasted = Attachments.fromPasteboard() else { return event }
            add(pasted)
            return nil
        }
    }

    /// Tracks whether ⌘ (and ⇧⌘) are held so the composer border and primary submit button
    /// always reflect whichever action pressing Return will trigger.
    private func installFlagsMonitor() {
        guard flagsMonitor == nil else { return }
        flagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { event in
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let cmd = flags.contains(.command)
            let shiftCmd = cmd && flags.contains(.shift)
            if commandHeld != cmd { commandHeld = cmd }
            if shiftCommandHeld != shiftCmd { shiftCommandHeld = shiftCmd }
            return event
        }
    }

    /// Apple's own dictation, into the message box: focuses it, then runs Edit → Start
    /// Dictation (the same thing pressing Fn twice does).
    private func startDictation() {
        composerFocused = true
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
        add(panel.urls.compactMap(importOrReport))
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        var accepted = false
        for provider in providers {
            if Attachments.importDrop(provider, completion: { result in
                Task { @MainActor in
                    switch result {
                    case .success(let attachment): add([attachment])
                    case .failure(let error): attachError = error.localizedDescription
                    }
                }
            }) { accepted = true }
        }
        return accepted
    }

    private func importOrReport(_ url: URL) -> Attachment? {
        do { return try Attachments.importFile(url) } catch {
            attachError = error.localizedDescription
            return nil
        }
    }

    private func add(_ new: [Attachment]) {
        attachError = nil
        attachments += new
        composerFocused = true
    }

    private func applyPendingNotes(_ text: String, files: [Attachment]) {
        let added = files.filter { file in !attachments.contains(where: { $0.id == file.id }) }
        if !added.isEmpty { attachments.insert(contentsOf: added, at: 0) }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            let current = draft.trimmingCharacters(in: .whitespacesAndNewlines)
            draft = current.isEmpty ? trimmed : current + "\n\n" + trimmed
        }
        composerFocused = true
    }

    private var attachmentTray: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(attachments) { attachment in
                    let canAnnotate = attachment.kind == .image || attachment.isPDF
                    AttachmentChip(
                        attachment: attachment,
                        onAnnotate: canAnnotate ? { annotatingPending = attachment } : nil,
                        onRemove: {
                            attachments.removeAll { $0.id == attachment.id }
                            Attachments.remove([attachment])
                        }
                    )
                }
            }
            .padding(.vertical, 2)
        }
    }

    // MARK: - Transcript

    private var transcript: some View {
        ScrollViewReader { proxy in
            let page = findWindow.map(windowPage) ?? transcriptPage()
            let allTurns = session.transcriptLoaded ? session.allTurns : []
            let firstShownIndex = session.transcriptStart + page.start
            ScrollView {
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
                    EmptyChatView(session: session) { draft = $0; submit() }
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
                            Button { findWindow = nil; keepBottom(proxy) } label: {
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
                                Label(session.transcriptLoading ? "Loading earlier messages…" : "Load earlier messages", systemImage: "arrow.up.circle")
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity, minHeight: 28)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(session.transcriptLoading)
                            .frame(maxWidth: .infinity)
                            .padding(.bottom, 10)
                            .id("loadEarlierMessages")
                            .accessibilityIdentifier("loadEarlierMessages")
                            .help(helpText)
                            if let problem = session.transcriptProblem {
                                Text(problem).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        ForEach(page.rows) { row in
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
                    .environment(\.replyActionResolver, ReplyActionResolver(
                        items: session.items,
                        send: { [weak session] in session?.send($0) },
                        tint: appearance.style.agentColor(for: session),
                        copyToPrompt: { text in
                            draft = SendDelayPreference.combine(draft, with: text)
                            composerFocused = true
                        }
                    ))
                    .environment(\.openAgentBrowser) {
                        AgentBrowserClient.shared.selectSessionTab(session.id)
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
            .task(id: session.id) {
                // The eager stack needs its first layout before ScrollViewReader can
                // find the bottom. Do this only on entry, not when loading older rows.
                await Task.yield()
                guard !Task.isCancelled else { return }
                proxy.scrollTo("bottom", anchor: .bottom)
                Diagnostics.signposts.emitEvent("Chat shown")
                keepBottom(proxy)
            }
            .onChange(of: session.isRunning) { _, running in
                if !running { stopStatus = nil; requestingStop = false }
                // The typing dots appear when the agent starts, after the message showed: keep them in view.
                else if !find.isOpen { keepBottom(proxy) }
            }
            .onChange(of: session.items.count) {
                if find.isOpen { find.recompute() }
            }
            .onChange(of: session.items.last?.id) { oldID, newID in
                guard !find.isOpen, oldID != nil, newID != nil, oldID != newID else { return }
                if olderPageAnchor == nil && !pendingTurnReveal && pendingTurnJumpID == nil {
                    scrollToBottom(proxy)
                }
            }
            .onChange(of: model.delayedPrompts[session.id]) { _, delayed in
                if delayed != nil, !find.isOpen { scrollToBottom(proxy) }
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
            .onChange(of: session.items.last?.text) { scrollToBottom(proxy) }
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
        for delay in [0, 0.12, 0.28] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { proxy.scrollTo("bottom", anchor: .bottom) }
        }
    }

    private func scrollToBottom(_ proxy: ScrollViewProxy) {
        withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo("bottom", anchor: .bottom) }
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
                    .environment(\.approvalContext, DeskText.context(of: session, in: model))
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
            composerContent
        }
    }

    private var composerContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            if session.hasBackgroundWork {
                BackgroundWorkBar(session: session, color: appearance.style.agentColor(for: session))
                    .padding(.leading, isAskingQuestion ? 0 : Self.composerTextLeading)
            }
            if waitingCard != nil { waitingTray }
            if RuntimeOutbox.shared.status(session.id) != nil {
                PendingSaveLabel(session: session)
                    .padding(.leading, isAskingQuestion ? 0 : Self.composerTextLeading)
            }
            if !isAskingQuestion {
                if !commandMatches.isEmpty { commandMenu }
                if draft.hasPrefix("!") {
                    Label("Runs in your shell in \((session.workingFolder as NSString).abbreviatingWithTildeInPath). The output goes to \(session.record.backend.label) with your next message.",
                          systemImage: "terminal")
                        .font(.caption).foregroundStyle(.secondary)
                        .padding(.leading, Self.composerTextLeading)
                }
                if !attachments.isEmpty { attachmentTray }
                if !nextSteps.isEmpty && !session.isRunning { nextStepsRow }
                if let attachError {
                    Label(attachError, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
                }
                composerRow
            } else {
                modelStatus
            }
        }
        .padding(.horizontal, compact ? 16 : 20)
        .padding(.vertical, compact ? 10 : 12)
        .frame(maxWidth: appearance.style.contentWidth + 40)
        .frame(maxWidth: .infinity)
        .background(Theme.currentBackground.map { AnyShapeStyle($0) } ?? AnyShapeStyle(.bar))
    }

    // MARK: - Slash commands

    /// Claude Code's commands and skills (including the project's), or Codex's skills.
    private var availableCommands: [SlashCommand] { session.availableSlashCommands }

    /// Shown while the draft is "/" plus a partial command name.
    private var commandMatches: [SlashCommand] {
        guard draft.hasPrefix("/"), !draft.contains(where: \.isWhitespace), draft != dismissedCommandDraft else { return [] }
        return Array(SlashCommand.matches(String(draft.dropFirst()), in: availableCommands).prefix(8))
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
                    .background(RoundedRectangle(cornerRadius: 6).fill(index == commandIndex ? Color.highlight.opacity(0.18) : .clear))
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
        commandIndex = (commandIndex + offset + count) % count
        return .handled
    }

    private func completeCommand() -> KeyPress.Result {
        let matches = commandMatches
        guard !matches.isEmpty else { return .ignored }
        complete(matches[min(commandIndex, matches.count - 1)])
        return .handled
    }

    private func complete(_ command: SlashCommand) {
        draft = "/\(command.name) "
        composerFocused = true
    }

    private var canSend: Bool {
        !session.isRestartingThread && (!draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty)
    }

    private var canQueue: Bool {
        canSend && !draft.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("!")
    }

    /// While the session is turning (and the draft isn't a `!` shell command), Return and the primary
    /// composer button default to queuing; holding ⌘ (or pressing ⌘↩) sends instead (with timer).
    /// When the session is idle, even with queued messages waiting, sending goes straight to the session.
    private var defaultsToQueue: Bool {
        session.isRunning && !draft.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("!")
    }

    /// Full-width stacked composer card (Shelby, 2026-12-08): queued prompts dock as a flush top
    /// shelf inside the same container above the prompt box, with attach, permissions, context,
    /// model/effort, dictation, and send/queue controls tucked below.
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
                    embedded: true
                )
                .id("queued-tray")
                Divider().opacity(0.55)
            }
            VStack(alignment: .leading, spacing: 8) {
                // Grows with the message to just under half the chat, then scrolls. Return sends;
                // Shift-Return starts a new line. ⌘↩ while the agent works stops it and sends now.
                ComposerBox(text: $draft,
                        placeholder: model.delayedPrompts[session.id] != nil
                            ? "Add to pending prompt\u{2026}"
                            : session.isRunning ? "Queue a message while it works\u{2026}"
                            : nextSteps.first.map { "\($0)  \u{21E5}" } ?? "Message \(session.record.backend.label)",
                        isFocused: $composerFocused,
                        maxHeight: max(8 * 20, chatHeight * 0.45),
                        onKey: { key, modifiers in
                            switch key {
                            case .return:
                                if modifiers.contains(.command), modifiers.contains(.shift) {
                                    if canQueue { submit(now: false, queue: true) }
                                    return true
                                }
                                if modifiers.contains(.command) {
                                    if defaultsToQueue, canSend {
                                        // Holding ⌘ / pressing ⌘↩ while messages are queued sends immediately (with send-delay timer if enabled).
                                        submit(now: false, queue: false, bypassQueuePrompt: true)
                                        return true
                                    }
                                    if session.isRunning || model.delayedPrompts[session.id] != nil {
                                        submit(now: true); return true
                                    }
                                }
                                return completeCommand() == .handled
                            case .up:
                                if moveCommandSelection(-1) == .handled { return true }
                                if draft.isEmpty, model.delayedPrompts[session.id] != nil { recallDelayedPrompt(); return true }
                                return false
                            case .down: return moveCommandSelection(1) == .handled
                            case .tab:
                                if completeCommand() == .handled { return true }
                                return pickNextStep(1)
                            case .digit(let number):
                                if number == 0, !nextSteps.isEmpty { NextSteps.shared.dismiss(session); return true }
                                return pickNextStep(number)
                            case .escape:
                                if !commandMatches.isEmpty { dismissedCommandDraft = draft; return true }
                                if model.delayedPrompts[session.id] != nil { recallDelayedPrompt(); return true }
                                return false
                            }
                        },
                        onSubmit: submit)
                .onChange(of: draft) { commandIndex = 0 }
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

                    modeMenu.fixedSize()
                    UsageMeter(compact: compact, session: session,
                               color: appearance.style.agentColor(for: session)).fixedSize()
                }
                .font(.caption)
                .foregroundStyle(.secondary)

                HStack(spacing: 8) {
                    currentModelPicker
                        .font(.caption)
                        .foregroundStyle(.secondary)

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
            .strokeBorder(composerEnterColor.opacity(composerFocused ? 0.8 : 0.45),
                          lineWidth: composerFocused ? 1.5 : 1))
        .animation(.easeOut(duration: 0.15), value: session.record.backend)
        .animation(.easeOut(duration: 0.15), value: enterWillQueue)
    }

    /// True when pressing Return right now will queue the message instead of sending it.
    private var enterWillQueue: Bool {
        defaultsToQueue ? !commandHeld : shiftCommandHeld
    }

    /// Color of whichever action pressing Return will perform right now (queue blue vs model color).
    private var composerEnterColor: Color {
        enterWillQueue ? appearance.style.queuedColor : appearance.style.agentColor(for: session)
    }

    @ViewBuilder
    private var composerActionButtons: some View {
        let accent = appearance.style.agentColor(for: session)
        let queueColor = appearance.style.queuedColor
        if defaultsToQueue {
            let sendOnClick = commandHeld
            Button {
                tileContext?.activate()
                submit(now: false, queue: true, sendNext: true, bypassQueuePrompt: true, requiresActiveTile: false)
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
                let heldNow = commandHeld || NSEvent.modifierFlags.contains(.command)
                if heldNow {
                    submit(now: false, queue: false, bypassQueuePrompt: true, requiresActiveTile: false)
                } else {
                    submit(now: false, queue: true, bypassQueuePrompt: true, requiresActiveTile: false)
                }
            } label: {
                let active = sendOnClick ? canSend : canQueue
                let fill = sendOnClick ? accent : queueColor
                Image(systemName: sendOnClick ? "arrow.up" : "clock.fill")
                    .font(.system(size: 12.5, weight: .bold))
                    .foregroundStyle(active ? Color.white : Color.secondary)
                    .frame(width: 26, height: 26)
                    .background(Circle().fill(active ? fill : Color.primary.opacity(0.09)))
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
            let queueIsPrimary = shiftCommandHeld
            Button {
                tileContext?.activate()
                submit(now: false, queue: true, requiresActiveTile: false)
            } label: {
                let highlight = queueIsPrimary && canQueue
                Image(systemName: "clock.fill")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(highlight ? Color.white : canQueue ? Color.primary.opacity(0.85) : Color.secondary)
                    .frame(width: 26, height: 26)
                    .background(Circle().fill(highlight ? queueColor : Color.primary.opacity(canQueue ? 0.14 : 0.09)))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(!canQueue)
            .accessibilityLabel("Queue")
            .accessibilityIdentifier("queueComposerMessage")
            .help("Queue message instead of sending (\u{21E7}\u{2318}\u{21A9})")

            Button {
                tileContext?.activate()
                submit(now: false, requiresActiveTile: false)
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
            // Named for VoiceOver and for assistants that work the Mac through Accessibility,
            // which otherwise only see an unnamed arrow icon.
            .accessibilityLabel("Send")
            .help(session.isRunning ? "Add to the current reply (\u{21A9}), \u{21E7}\u{2318}\u{21A9} to queue, or \u{2318}\u{21A9} to stop and send now" : "Send (\u{21A9}) — \u{21E7}\u{2318}\u{21A9} to queue")
        }
    }

    // MARK: - Next Steps (Settings → Plugins)

    private var nextSteps: [String] { session.isRunning ? [] : NextSteps.shared.suggestions(for: session) }

    /// Puts suggestion `number` (1-based) in the box as a draft to edit; never sends it.
    private func pickNextStep(_ number: Int) -> Bool {
        let steps = nextSteps
        guard draft.isEmpty, steps.indices.contains(number - 1) else { return false }
        draft = steps[number - 1]
        composerFocused = true
        return true
    }

    /// One suggestion per line, in full (long ones wrap), so each can be read before picking.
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
                    draft = step
                    composerFocused = true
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

    private func recallDelayedPrompt() {
        guard let recalled = model.recallDelayedPrompt(for: session.id) else { return }
        draft = SendDelayPreference.combine(recalled.text, with: draft)
        if !recalled.attachments.isEmpty {
            attachments.insert(contentsOf: recalled.attachments, at: 0)
        }
        composerFocused = true
    }

    private func recallQueuedItem(_ item: DisplayItem) {
        draft = SendDelayPreference.combine(item.text, with: draft)
        if let files = item.attachments, !files.isEmpty {
            attachments.insert(contentsOf: files, at: 0)
        }
        session.removeQueued(item.id)
        composerFocused = true
    }

    private func submit() {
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
        if !canSend {
            if now, model.delayedPrompts[session.id] != nil {
                model.flushDelayedPrompt(for: session, now: session.isRunning)
            }
            return
        }
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = draft
        let files = attachments
        draft = ""
        attachments = []
        attachError = nil
        if queue {
            session.enqueue(text, attachments: files, sendNext: sendNext)
        } else if !now, SendDelayPreference.isEnabled, !trimmed.hasPrefix("!") {
            model.stageDelayedPrompt(for: session, text: text, attachments: files, seconds: SendDelayPreference.seconds)
            composerFocused = true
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
            DeskModel.shared.agents.first(where: { $0.id == aid })
        }
        return HStack(alignment: .center, spacing: 10) {
            if let headerAgent {
                DeskAgentAvatar(agent: headerAgent, size: 26)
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
            if commandMatches.isEmpty {
                Button("Stop", action: requestStop)
                    .keyboardShortcut(tileActive && !editingTitle ? KeyboardShortcut(.escape, modifiers: []) : nil)
                    .opacity(0)
                    .accessibilityHidden(true)
            }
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
        composerFocused = false
        editingTitle = true
        // Once the field is in the window: asked for in the same update, focus went nowhere
        // (typing landed in the sidebar's search).
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { titleFieldFocused = true }
    }

    private func endTitleEdit() {
        editingTitle = false
        composerFocused = true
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
            Text("This session is archived. Sending a message brings it back.")
            Spacer()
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
            AgentBrowserClient.shared.openURL(url.absoluteString, forSession: session.id)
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
            }
            currentModelPicker
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    /// How much the active agent may do without asking. Changes apply right away.
    private var modeMenu: some View {
        ModePicker(
            modes: PermissionModes.modes(for: session.record.backend),
            current: session.mode,
            // Named as New Chat and Session Settings name it, on the phone too.
            header: "Permissions",
            showsIcons: session.record.backend == .codex,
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

struct TypingIndicator: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TypingDots(animated: !reduceMotion)
            .frame(width: 26, height: 12)
            .padding(.vertical, 4)
    }
}

/// Three dots in a gentle wave, drawn and animated by Core Animation so SwiftUI does
/// no work per frame.
private struct TypingDots: NSViewRepresentable {
    var animated: Bool

    func makeNSView(context: Context) -> NSView { DotsNSView(animated: animated) }
    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class DotsNSView: NSView {
        private var dots: [CALayer] = []

        init(animated: Bool) {
            super.init(frame: .zero)
            wantsLayer = true
            for i in 0..<3 {
                let dot = CALayer()
                dot.backgroundColor = NSColor.secondaryLabelColor.cgColor
                dot.cornerRadius = 3
                dot.opacity = 0.3
                layer?.addSublayer(dot)
                dots.append(dot)
                guard animated else { continue }
                let fade = CABasicAnimation(keyPath: "opacity")
                fade.fromValue = 0.3
                fade.toValue = 1
                let rise = CABasicAnimation(keyPath: "transform.translation.y")
                rise.fromValue = 0
                rise.toValue = 2.5
                let group = CAAnimationGroup()
                group.animations = [fade, rise]
                group.duration = 0.5
                group.autoreverses = true
                group.repeatCount = .infinity
                group.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                group.beginTime = CACurrentMediaTime() + Double(i) * 0.16
                dot.add(group, forKey: "wave")
            }
        }

        required init?(coder: NSCoder) { fatalError() }

        override func layout() {
            super.layout()
            for (i, dot) in dots.enumerated() {
                dot.frame = CGRect(x: CGFloat(i) * 10, y: bounds.midY - 3, width: 6, height: 6)
            }
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            effectiveAppearance.performAsCurrentDrawingAppearance {
                for dot in dots { dot.backgroundColor = NSColor.secondaryLabelColor.cgColor }
            }
        }
    }
}

/// A prompt waiting out the user's send-delay countdown, rendered with the selected countdown
/// animation style and Recall & Edit / Send Now actions underneath.
struct QueuedMessagesTray: View {
    let items: [DisplayItem]
    let isRunning: Bool
    let autoResume: Bool
    let autoResumePausedReason: String?
    let accent: Color
    var sendColor: Color? = nil
    let maxHeight: CGFloat
    let onToggleAutoResume: (Bool) -> Void
    let onSelectAllAutoSend: (Bool) -> Void
    let onReorder: ([UUID]) -> Void
    let onSend: (UUID) -> Void
    let onSendNext: (UUID) -> Void
    let onSendAll: () -> Void
    let onEdit: (DisplayItem) -> Void
    let onRemove: (UUID) -> Void
    let onClearAll: () -> Void
    var embedded: Bool = false

    @State var expanded = false
    @State private var confirmingClearAll = false
    @State private var headerHeight: CGFloat = 48
    @State private var contentHeight: CGFloat = 0
    @State private var draggingID: UUID?

    private var sendLabel: String { isRunning ? "Send Now" : "Send" }
    private var resolvedSendColor: Color { sendColor ?? accent }
    private var armedItem: DisplayItem? { items.first { $0.sendNext == true } }
    private var selectedCount: Int { items.filter { $0.sendNext == true }.count }
    private var allSelected: Bool { !items.isEmpty && selectedCount == items.count }
    private var isPaused: Bool { autoResume && autoResumePausedReason != nil }
    private var isSingle: Bool { items.count == 1 }
    private var maxBodyHeight: CGFloat { max(60, maxHeight - (isSingle ? 0 : headerHeight) - 2) }

    var body: some View {
        VStack(alignment: .trailing, spacing: 8) {
            collapsibleCard
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.top, embedded ? 0 : 6)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("queued-messages-tray")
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
        QueuedActionIconButton(
            systemImage: isPaused ? "pause.fill" : "repeat",
            glyphSize: 12,
            label: autoResume ? (isPaused ? "Auto-resume paused" : "Auto-resume on") : "Auto-resume off",
            help: autoResume
                ? (isPaused
                   ? "Auto-resume paused (\(autoResumePausedReason ?? "needs input")). Click to turn off."
                   : "Auto-resume on: sends selected queued prompts one by one when each turn finishes (pauses if a reply needs you). Click to turn off.")
                : "Turn on Auto-resume to send selected queued prompts automatically after each turn (unless a reply needs you)",
            style: autoResume ? .filled(isPaused ? Color.attention : accent) : .neutral(emphasized: true),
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
        QueuedDoubleArrowIconButton(
            label: isRunning ? "Send All Now" : "Send All",
            help: isRunning ? "Stop the current turn and send all queued messages together" : "Send all queued messages together",
            style: expanded && !autoResume ? .filled(accent) : .neutral(emphasized: true),
            identifier: "queued-send-all",
            action: onSendAll
        )
    }

    @ViewBuilder
    private func removeButton(for item: DisplayItem) -> some View {
        QueuedActionIconButton(
            systemImage: "trash",
            glyphSize: 11.5,
            label: "Remove from queue",
            help: "Remove from queue",
            style: .tinted(.red),
            identifier: "queued-remove"
        ) {
            onRemove(item.id)
        }
    }

    @ViewBuilder
    private func rowActionButtons(for item: DisplayItem) -> some View {
        let isNext = isRunning && item.sendNext == true
        HStack(spacing: 6) {
            if isRunning && !autoResume {
                QueuedActionIconButton(
                    systemImage: "arrow.turn.down.right",
                    label: isNext ? "Sending Next" : "Send Next",
                    help: isNext
                        ? "Will auto-send as soon as this turn finishes (click to cancel)"
                        : "Auto-send right after the current turn finishes",
                    // Off: white like the other buttons (Shelby, 2026-12-08); on: the queued color.
                    style: isNext ? .filled(accent) : .neutral(emphasized: true),
                    identifier: "queued-send-next"
                ) {
                    onSendNext(item.id)
                }
            }
            QueuedActionIconButton(
                systemImage: "pencil",
                label: "Edit",
                help: "Move back to message box",
                style: .neutral(emphasized: false),
                identifier: "queued-edit"
            ) {
                onEdit(item)
            }
            QueuedActionIconButton(
                systemImage: "arrow.up",
                label: sendLabel,
                help: isRunning ? "Stop the current turn and send immediately" : "Send message",
                style: .filled(resolvedSendColor),
                identifier: "queued-send-now"
            ) {
                onSend(item.id)
            }
        }
    }

    @ViewBuilder
    private func reorderStepper(at index: Int) -> some View {
        VStack(spacing: 0) {
            Button { moveItem(at: index, by: -1) } label: {
                Image(systemName: "chevron.up")
                    .font(.system(size: 9.5, weight: .bold))
                    .frame(width: 18, height: 13)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(index == 0 ? .quaternary : .secondary)
            .disabled(index == 0)
            .help("Move up in queue")
            .accessibilityLabel("Move up")
            .accessibilityIdentifier("queued-move-up")

            Button { moveItem(at: index, by: 1) } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 9.5, weight: .bold))
                    .frame(width: 18, height: 13)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(index + 1 >= items.count ? .quaternary : .secondary)
            .disabled(index + 1 >= items.count)
            .help("Move down in queue")
            .accessibilityLabel("Move down")
            .accessibilityIdentifier("queued-move-down")
        }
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
                // clicking anywhere on the header bar toggles expand/collapse (Shelby, 2026-12-08).
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 8) {
                        autoResumeToggleButton

                        Text(headerTitle)
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(isPaused ? Color.attention : (autoResume ? accent : .primary))
                            .lineLimit(1)
                            .allowsHitTesting(false)

                        Spacer(minLength: 4)

                        sendAllIconButton

                        Image(systemName: expanded ? "chevron.up" : "chevron.down")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 22, height: 24)
                            .allowsHitTesting(false)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)

                    if !expanded, let reason = autoResumePausedReason, autoResume {
                        Text(reason)
                            .font(.caption)
                            .foregroundStyle(Color.attention)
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
                    .help(expanded ? "Minimize queued messages" : "Expand queued messages")
                    .accessibilityLabel(expanded ? "Minimize queued messages" : "Expand queued messages")
                    .accessibilityIdentifier("queued-toggle")
                    // Clearing them all: right-click the header, out of the header's buttons (Shelby, 2026-12-08).
                    .contextMenu {
                        Button("Clear All \(items.count) Queued…", role: .destructive) {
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
        .background {
            if embedded {
                (isPaused ? Color.attention : accent).opacity((isSingle && isNextArmed) || autoResume ? 0.12 : 0.07)
            } else {
                ZStack {
                    if !expanded && !isSingle {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(accent.opacity(0.05))
                            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(accent.opacity(0.22), lineWidth: 1))
                            .padding(.horizontal, 6)
                            .offset(y: 4)
                    }
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(Color(nsColor: .controlBackgroundColor))
                        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).fill((isPaused ? Color.attention : accent).opacity((isSingle && isNextArmed) || autoResume ? 0.11 : 0.07)))
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .strokeBorder(
                                    (isPaused ? Color.attention : accent).opacity((isSingle && isNextArmed) || autoResume ? 0.55 : 0.32),
                                    style: (isSingle && !isNextArmed && !autoResume)
                                        ? StrokeStyle(lineWidth: 1, dash: [4, 3])
                                        : StrokeStyle(lineWidth: (isSingle && isNextArmed) || autoResume ? 1.25 : 1)
                                )
                        )
                }
            }
        }
        .padding(.bottom, (embedded || expanded || isSingle) ? 0 : 4)
    }

    @ViewBuilder
    private func expandedBody(singleItem: DisplayItem?) -> some View {
        if let singleItem {
            VStack(alignment: .leading, spacing: 8) {
                if autoResume {
                    autoResumeSubbar(singleItem: singleItem)
                }
                HStack(alignment: .top, spacing: 10) {
                    removeButton(for: singleItem)
                    VStack(alignment: .leading, spacing: 6) {
                        if !singleItem.text.isEmpty {
                            Text(singleItem.text)
                                .font(.callout)
                                .foregroundStyle(autoResume && singleItem.sendNext != true ? .secondary : .primary)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.top, 5)
                        }
                        if let files = singleItem.attachments, !files.isEmpty {
                            QueuedThumbnails(attachments: files)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    rowActionButtons(for: singleItem)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, embedded ? 9 : 12)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                if autoResume {
                    autoResumeSubbar(singleItem: nil)
                    Divider().opacity(0.35)
                }
                ForEach(Array(items.enumerated()), id: \.element.id) { idx, item in
                    let isSelected = item.sendNext == true
                    let isNext = isRunning && isSelected
                    HStack(alignment: .top, spacing: 8) {
                        removeButton(for: item)
                        HStack(spacing: 8) {
                            reorderStepper(at: idx)
                            if autoResume {
                                Button { onSendNext(item.id) } label: {
                                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                        .font(.system(size: 16, weight: .semibold))
                                        .foregroundStyle(isSelected ? accent : .secondary)
                                        .frame(width: 20, height: 20)
                                        .contentShape(Circle())
                                }
                                .buttonStyle(.plain)
                                .help(isSelected ? "Included in Auto-resume (click to skip)" : "Click to include in Auto-resume")
                                .accessibilityLabel(isSelected ? "Selected for Auto-resume" : "Not selected for Auto-resume")
                                .accessibilityIdentifier("queued-auto-checkbox")
                            } else {
                                Text("\(idx + 1)")
                                    .font(.caption2.weight(.bold).monospacedDigit())
                                    .foregroundStyle(isNext ? .white : .secondary)
                                    .frame(width: 18, height: 18)
                                    .background(Circle().fill(isNext ? accent : Color.primary.opacity(0.08)))
                            }
                        }
                        .frame(height: 26)
                        VStack(alignment: .leading, spacing: 6) {
                            if !item.text.isEmpty {
                                Text(item.text)
                                    .font(.callout)
                                    .foregroundStyle(autoResume && !isSelected ? .secondary : .primary)
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .padding(.top, 5)
                            }
                            if let files = item.attachments, !files.isEmpty {
                                QueuedThumbnails(attachments: files)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        rowActionButtons(for: item)
                    }
                    .padding(.vertical, 2)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(draggingID == item.id ? accent.opacity(0.10) : Color.clear)
                    )
                    .onDrag {
                        draggingID = item.id
                        return NSItemProvider(object: item.id.uuidString as NSString)
                    }
                    .onDrop(of: [.plainText], delegate: QueuedReorderDropDelegate(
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
    private func autoResumeSubbar(singleItem: DisplayItem?) -> some View {
        HStack(spacing: 8) {
            if let reason = autoResumePausedReason {
                Label("\(reason) — reply to continue", systemImage: "pause.circle.fill")
                    .font(.caption)
                    .foregroundStyle(Color.attention)
            } else if let singleItem {
                Button { onSendNext(singleItem.id) } label: {
                    HStack(spacing: 6) {
                        Image(systemName: singleItem.sendNext == true ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(singleItem.sendNext == true ? accent : .secondary)
                        Text(singleItem.sendNext == true
                             ? "Will auto-send when turn finishes (unless reply needs you)"
                             : "Skipped — click to include in Auto-resume")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("queued-auto-checkbox")
            } else {
                Text("Checked prompts send one by one · pauses if a reply needs you · drag to reorder")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            if singleItem != nil {
                Button("Turn off") { onToggleAutoResume(false) }
                    .buttonStyle(.plain)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(accent)
            } else {
                if !isRunning, let firstSelected = armedItem {
                    Button("Start") { onSend(firstSelected.id) }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.mini)
                        .tint(accent)
                }
                Button(allSelected ? "Select None" : "Select All") {
                    onSelectAllAutoSend(!allSelected)
                }
                .buttonStyle(.plain)
                .font(.caption.weight(.medium))
                .foregroundStyle(accent)
                .accessibilityIdentifier("queued-auto-select-all")
            }
        }
    }

    private func previewText(for item: DisplayItem) -> String {
        let trimmed = item.text.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\n", with: " ")
        if !trimmed.isEmpty { return trimmed }
        if let n = item.attachments?.count, n > 0 { return "\(n) attachment\(n == 1 ? "" : "s")" }
        return "Queued message"
    }
}

/// A queued prompt's attachments in a compact horizontal row underneath the message text,
/// scaling down gracefully without upscaling tiny images or cropping wide screenshots.
private struct QueuedThumbnails: View {
    let attachments: [Attachment]
    @Environment(\.reviewImage) private var review

    var body: some View {
        let images = attachments.filter { $0.kind == .image }
        let others = attachments.count - images.count
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(images) { image in
                    Button { review.open(image) } label: {
                        QueuedImageTile(attachment: image)
                    }
                    .buttonStyle(.plain)
                    .help("View \(image.name)")
                }
                if others > 0 {
                    Label("\(others) file\(others == 1 ? "" : "s")", systemImage: "paperclip")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.primary.opacity(0.06)))
                }
            }
        }
        .accessibilityIdentifier("queued-thumbnails")
    }
}

private struct QueuedImageTile: View {
    let attachment: Attachment
    @State private var image: NSImage?
    private static let maxWidth: CGFloat = 96
    private static let maxHeight: CGFloat = 52

    init(attachment: Attachment) {
        self.attachment = attachment
        _image = State(initialValue: TranscriptImages.cachedThumbnail(attachment.url, maxPixels: 240))
    }

    private func displaySize(for nsImage: NSImage) -> CGSize {
        // Never upscale tiny screenshots/icons beyond their natural @2x logical size.
        let naturalW = max(1, nsImage.size.width / 2)
        let naturalH = max(1, nsImage.size.height / 2)
        let scale = min(1, Self.maxWidth / naturalW, Self.maxHeight / naturalH)
        return CGSize(width: max(28, (naturalW * scale).rounded()), height: max(28, (naturalH * scale).rounded()))
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        Group {
            if let image {
                let sz = displaySize(for: image)
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: sz.width, height: sz.height)
                    .background(Color.primary.opacity(0.05))
                    .clipShape(shape)
                    .overlay(shape.strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.75))
            } else {
                shape
                    .fill(.quaternary.opacity(0.45))
                    .frame(width: 56, height: Self.maxHeight)
            }
        }
        .task(id: attachment.path) {
            guard image == nil else { return }
            image = await TranscriptImages.thumbnail(attachment.url, maxPixels: 240)
        }
    }
}

private struct QueuedReorderDropDelegate: DropDelegate {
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

private struct QueuedDoubleArrowIconButton: View {
    let label: String
    let help: String
    let style: QueuedActionIconButton.Style
    let identifier: String
    let action: () -> Void
    @State private var hovering = false

    private var iconColor: Color {
        switch style {
        case .filled: return .white
        case .tinted(let accent): return accent
        case .neutral(let emphasized): return (emphasized || hovering) ? .primary : .secondary
        }
    }

    private var fillColor: Color {
        switch style {
        case .filled(let accent): return accent.opacity(hovering ? 0.9 : 1)
        case .tinted(let accent): return accent.opacity(hovering ? 0.28 : 0.18)
        case .neutral(let emphasized): return Color.primary.opacity(hovering ? 0.16 : (emphasized ? 0.11 : 0.06))
        }
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: -3) {
                Image(systemName: "arrow.up")
                Image(systemName: "arrow.up")
            }
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(iconColor)
            .frame(width: 28, height: 28)
            .background(Circle().fill(fillColor))
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(help)
        .accessibilityLabel(label)
        .accessibilityIdentifier(identifier)
    }
}

private struct QueuedActionIconButton: View {
    enum Style {
        case filled(Color)
        case tinted(Color)
        case neutral(emphasized: Bool)
    }

    let systemImage: String
    var glyphSize: CGFloat = 12
    let label: String
    let help: String
    let style: Style
    let identifier: String
    let action: () -> Void
    @State private var hovering = false

    private var iconColor: Color {
        switch style {
        case .filled:
            return .white
        case .tinted(let accent):
            return accent
        case .neutral(let emphasized):
            return (emphasized || hovering) ? .primary : .secondary
        }
    }

    private var fillColor: Color {
        switch style {
        case .filled(let accent):
            return accent.opacity(hovering ? 1.0 : 0.90)
        case .tinted(let accent):
            return accent.opacity(hovering ? 0.26 : 0.16)
        case .neutral(let emphasized):
            if emphasized {
                return Color.primary.opacity(hovering ? 0.22 : 0.14)
            }
            return Color.primary.opacity(hovering ? 0.16 : 0.09)
        }
    }

    private var borderColor: Color {
        switch style {
        case .filled(let accent):
            return accent.opacity(0.25)
        case .tinted(let accent):
            return accent.opacity(hovering ? 0.55 : 0.36)
        case .neutral:
            return Color.primary.opacity(hovering ? 0.24 : 0.14)
        }
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: glyphSize, weight: .semibold))
                .foregroundStyle(iconColor)
                .frame(width: 26, height: 26)
                .background(Circle().fill(fillColor))
                .overlay(Circle().strokeBorder(borderColor, lineWidth: 1))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(help)
        .accessibilityLabel(label)
        .accessibilityIdentifier(identifier)
    }
}

private struct DelayedPromptRow: View {
    let prompt: AppModel.DelayedPrompt
    let agent: Backend
    let onRecall: () -> Void
    let onSendNow: () -> Void
    @Environment(\.readerStyle) private var style
    @Environment(\.bubbleTint) private var bubbleTint
    @AppStorage(SendDelayPreference.styleKey) private var styleRaw = SendDelayPreference.defaultStyle.rawValue

    private var delayStyle: SendDelayStyle { SendDelayPreference.style(for: styleRaw) }

    var body: some View {
        let bubbleColor = bubbleTint ?? style.color(for: agent)
        TimelineView(.animation) { context in
            let progress = SendDelayPreference.progress(from: prompt.startedAt, to: prompt.fireAt, now: context.date)
            let remaining = SendDelayPreference.remainingSeconds(until: prompt.fireAt, now: context.date)
            VStack(alignment: .trailing, spacing: 4) {
                HStack(alignment: .center, spacing: 8) {
                    VStack(alignment: .trailing, spacing: 4) {
                        if !prompt.attachments.isEmpty {
                            SentAttachments(attachments: prompt.attachments)
                                .delayedAttachmentsStyle(delayStyle, progress: progress)
                        }
                        if !prompt.text.isEmpty {
                            DelayedPromptBubble(
                                style: delayStyle,
                                progress: progress,
                                bubbleColor: bubbleColor,
                                fillOpacity: style.bubbleStrength,
                                cornerRadius: 14,
                                solidBubble: false,
                                animationTime: max(0, context.date.timeIntervalSince(prompt.startedAt))
                            ) {
                                Text(prompt.text)
                                    .font(style.body)
                                    .lineSpacing(style.lineSpacing)
                                    .multilineTextAlignment(.leading)
                                    .padding(.horizontal, 13)
                                    .padding(.vertical, 9)
                            }
                        }
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { onRecall() }
                    .help("Click to recall and edit, or type in the message box to combine with this prompt")

                    HStack(spacing: 6) {
                        DelayedPromptActionButton(
                            systemImage: "arrow.uturn.backward",
                            label: "Recall & Edit",
                            help: "Pull back into the message box to edit (Esc or \u{2191})",
                            accent: nil,
                            identifier: "delayed-recall",
                            action: onRecall
                        )
                        DelayedPromptActionButton(
                            systemImage: "arrow.up",
                            label: "Send Now",
                            help: "Send immediately (\u{2318}\u{21A9})",
                            accent: bubbleColor,
                            identifier: "delayed-send-now",
                            action: onSendNow
                        )
                    }
                }

                Label("Sending in \(remaining)s", systemImage: "clock")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.leading, 40)
        .padding(.top, 6)
    }
}

private struct DelayedPromptActionButton: View {
    let systemImage: String
    let label: String
    let help: String
    let accent: Color?
    let identifier: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(accent != nil ? Color.white : Color.primary)
                .frame(width: 28, height: 28)
                .background(
                    Circle().fill(
                        accent.map { $0.opacity(hovering ? 1.0 : 0.88) }
                            ?? Color.primary.opacity(hovering ? 0.16 : 0.09)
                    )
                )
                .overlay(
                    Circle().strokeBorder(
                        accent.map { $0.opacity(0.25) }
                            ?? Color.primary.opacity(hovering ? 0.24 : 0.14),
                        lineWidth: 1
                    )
                )
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(help)
        .accessibilityLabel(label)
        .accessibilityIdentifier(identifier)
    }
}

/// A removable attachment in the composer. Clicking an image or PDF opens notes/markup.
private struct AttachmentChip: View {
    let attachment: Attachment
    var onAnnotate: (() -> Void)? = nil
    let onRemove: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            if let onAnnotate {
                Button(action: onAnnotate) {
                    HStack(spacing: 6) {
                        AttachmentThumbnail(attachment: attachment, size: 28)
                        Text(attachment.name).lineLimit(1).truncationMode(.middle).frame(maxWidth: 160, alignment: .leading)
                        Image(systemName: "pencil").font(.caption).foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Click to add notes")
            } else {
                AttachmentThumbnail(attachment: attachment, size: 28)
                Text(attachment.name).lineLimit(1).truncationMode(.middle).frame(maxWidth: 160, alignment: .leading)
            }
            Button(action: onRemove) { Image(systemName: "xmark.circle.fill") }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Remove")
        }
        .font(.callout)
        .padding(.leading, 4)
        .padding(.trailing, 8)
        .padding(.vertical, 4)
        .background(RoundedRectangle(cornerRadius: 8).fill(.quaternary.opacity(0.7)))
    }
}

/// The mode button under the message box and its popover: each mode with its description,
/// a Recommended badge, and number keys to pick one.
private struct ModePicker: View {
    let modes: [PermissionMode]
    let current: PermissionMode
    let header: String
    let showsIcons: Bool
    /// Bumped by Chat → Choose Mode (⌘⇧P) to toggle the popover.
    var openRequest = 0
    var handlesKeyboardRequest: () -> Bool = { true }
    let onSelect: (String) -> Void
    @State private var isOpen = false

    var body: some View {
        Button { isOpen.toggle() } label: {
            HStack(spacing: 3) {
                HStack(spacing: 6) {
                    Image(systemName: current.systemImage)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 12, height: 12)
                    Text(current.title)
                }
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold))
            }
            .foregroundStyle(current.isUnrestricted ? Color.orange : Color.secondary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("\(current.title): \(current.detail). Click to change (\u{2318}\u{21E7}P).")
        .onChange(of: openRequest) {
            if isOpen || handlesKeyboardRequest() { isOpen.toggle() }
        }
        .popover(isPresented: $isOpen, arrowEdge: .top) {
            VStack(alignment: .leading, spacing: 2) {
                Text(header)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
                    .padding(.bottom, 4)
                ForEach(Array(modes.enumerated()), id: \.element.id) { index, mode in
                    ModeRow(mode: mode, number: index + 1, isCurrent: mode.id == current.id, showsIcon: showsIcons) {
                        onSelect(mode.id)
                        isOpen = false
                    }
                }
            }
            .padding(10)
            .frame(width: 380)
        }
    }
}

private struct ModeRow: View {
    let mode: PermissionMode
    let number: Int
    let isCurrent: Bool
    let showsIcon: Bool
    let select: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: select) {
            HStack(alignment: .center, spacing: 10) {
                if showsIcon {
                    Image(systemName: mode.systemImage)
                        .font(.system(size: 15))
                        .frame(width: 20)
                }
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(mode.title).font(.body)
                        if mode.isRecommended {
                            Text("Recommended")
                                .font(.caption)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(RoundedRectangle(cornerRadius: 4).fill(.quaternary))
                                .foregroundStyle(.secondary)
                        }
                    }
                    Text(mode.detail)
                        .font(.callout)
                        .foregroundStyle(mode.isUnrestricted ? AnyShapeStyle(Color.orange.opacity(0.85)) : AnyShapeStyle(.secondary))
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                if isCurrent {
                    Image(systemName: "checkmark").foregroundStyle(Color.highlight)
                }
                Text("\(number)")
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
            .foregroundStyle(mode.isUnrestricted ? Color.orange : Color.primary)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 6).fill(hovering ? Color.primary.opacity(0.08) : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .keyboardShortcut(KeyEquivalent(Character("\(number)")), modifiers: [])
    }
}

/// The project's GitHub repo in the toolbar: branch and sync state, with links out.
struct RepoChip: View {
    let repo: String
    let remote: GitRemote
    let status: GitStatus
    let folder: String
    let onSelectRemote: (String) -> Void
    let onShowIssues: () -> Void

    private var web: URL { URL(string: "https://github.com/\(repo)")! }

    private var syncText: String {
        var parts: [String] = []
        if let ahead = status.ahead, ahead > 0 { parts.append("\u{2191}\(ahead)") }
        if let behind = status.behind, behind > 0 { parts.append("\u{2193}\(behind)") }
        return parts.joined(separator: " ")
    }

    var body: some View {
        Menu {
            Button("Open on GitHub") { NSWorkspace.shared.open(web) }
            if let branch = status.branch {
                Button("Open Branch \u{201C}\(branch)\u{201D}") {
                    NSWorkspace.shared.open(web.appendingPathComponent("tree").appendingPathComponent(branch))
                }
            }
            Button("Issues\u{2026}") { onShowIssues() }
            Button("Issues on GitHub") { NSWorkspace.shared.open(web.appendingPathComponent("issues")) }
            Button("Pull Requests") { NSWorkspace.shared.open(web.appendingPathComponent("pulls")) }
            Divider()
            Button("Copy Clone URL") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(remote.url, forType: .string)
            }
            Button(GitStatusStore.shared.fetching.contains(folder) ? "Checking GitHub\u{2026}" : "Check for Updates") {
                Task { await GitStatusStore.shared.refresh(folder, fetch: true) }
            }
            let github = status.remotes.filter { $0.repo != nil }
            if github.count > 1 {
                Divider()
                Picker("Remote", selection: Binding(get: { remote.name }, set: onSelectRemote)) {
                    ForEach(github, id: \.name) { Text("\($0.name) (\($0.repo ?? ""))").tag($0.name) }
                }
            }
        } label: {
            ToolbarLabel([repo, status.branch, syncText.isEmpty ? nil : syncText, status.mainDriftText].compactMap { $0 }.joined(separator: " \u{00B7} "),
                         systemImage: "arrow.triangle.branch")
        }
        .help(helpText)
    }

    private var helpText: String {
        var text = "\(repo) on GitHub (remote \u{201C}\(remote.name)\u{201D})"
        if let branch = status.branch { text += ", branch \(branch)" }
        if let ahead = status.ahead, let behind = status.behind {
            text += ". \(ahead) to push, \(behind) to pull"
        } else {
            text += ". No upstream branch"
        }
        if let main = status.mainRef, let ahead = status.aheadOfMain, let behind = status.behindMain {
            text += ". Against \(main): \(ahead) commit\(ahead == 1 ? "" : "s") not on it, \(behind) on it not here"
            if let since = status.divergedAt { text += ", split off \(since.formatted(.relative(presentation: .named)))" }
        }
        return text + "."
    }
}

/// A toolbar menu's icon and title with a gap between them. The toolbar restyles a `Label`
/// (ignoring any label style), so this is a plain row it leaves alone.
struct ToolbarLabel: View {
    let title: String
    let systemImage: String

    init(_ title: String, systemImage: String) {
        self.title = title
        self.systemImage = systemImage
    }

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: systemImage)
            Text(title).lineLimit(1)
        }
    }
}

/// Icon then title with a little breathing room, for status controls.
struct SpacedLabelStyle: LabelStyle {
    var spacing: CGFloat = 6

    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: spacing) {
            configuration.icon
            configuration.title
        }
    }
}

/// Lays its content out at exactly the width it's offered, so the content's own minimum
/// never travels up to the column (the navigation split takes a column's minimum as a hard
/// floor and lays out past the window's edges when the window is narrower). Its height is
/// the content's, measured no narrower than the chat's minimum so a tiny probe doesn't wrap
/// text into a tall answer.
/// A right panel's widths.
struct InspectorSize: Equatable {
    var minimum: CGFloat
    var ideal: CGFloat
    var maximum: CGFloat
}

/// The main-window chat's right panel, so the window's sidebar makes room for it.
struct MainInspectorKey: PreferenceKey {
    static let defaultValue: InspectorSize? = nil
    static func reduce(value: inout InspectorSize?, nextValue: () -> InspectorSize?) { value = value ?? nextValue() }
}

struct FlexibleWidth: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let content = subviews.first else { return .zero }
        let measured = content.sizeThatFits(ProposedViewSize(width: proposal.width.map { max($0, ChatView.minWidth) },
                                                             height: nil))
        return CGSize(width: proposal.width ?? measured.width, height: measured.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        // Match measurement: a finite height redistributes image rows and can draw the
        // final messages past the scroll document's measured bottom.
        subviews.first?.place(at: CGPoint(x: bounds.midX, y: bounds.minY), anchor: .top,
                              proposal: ProposedViewSize(width: max(bounds.width, ChatView.minWidth), height: nil))
    }
}

/// Claude | Codex on an empty chat. A system segmented control always takes the macOS accent
/// color (blue); this one marks the choice in the text color instead: white in dark mode.
private struct AgentSwitch: View {
    let selection: Backend
    let onSelect: (Backend) -> Void

    var body: some View {
        HStack(spacing: 2) {
            ForEach(Backend.allCases) { backend in
                let selected = backend == selection
                Button { onSelect(backend) } label: {
                    Text(backend.label)
                        .font(.callout.weight(.medium))
                        .frame(width: 96, height: 24)
                        .foregroundStyle(selected ? Color.onHighlight : Color.primary)
                        .background(RoundedRectangle(cornerRadius: 6).fill(selected ? Color.primary : Color.clear))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.08)))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Model")
    }
}

/// A run of steps (tools, notes, thinking) folded into one row, like a thought: "18 steps ·
/// 4m 12s". While the agent works it shows the step it's on.
private struct StepGroup<Row: View>: View {
    let steps: [DisplayItem]
    let seconds: Int?
    let isActive: Bool
    @Binding var expanded: Bool
    @ViewBuilder let row: (DisplayItem) -> Row

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button { withAnimation(.easeOut(duration: 0.15)) { expanded.toggle() } } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                    Image(systemName: isActive ? "ellipsis" : "checklist")
                    Text(title)
                    if isActive, !expanded, let current = steps.last(where: { $0.kind == .tool || $0.kind == .assistant }) {
                        Text(ContentView.plainPreview(current.text))
                            .lineLimit(1)
                            .foregroundStyle(.tertiary)
                    }
                }
                .font(.callout)
                .foregroundStyle(.secondary)
                .shimmering(isActive)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if expanded {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(steps) { row($0) }
                }
                .padding(.leading, 18)
                .padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var title: String {
        let count = steps.count == 1 ? "1 step" : "\(steps.count) steps"
        if isActive { return "Working \u{00B7} " + count }
        return seconds.map { count + " \u{00B7} " + ChatSession.durationText($0) } ?? count
    }
}

/// A remembered row count; a class so filling it in during a render doesn't re-render.
private final class EarlierCount {
    var key = ""
    var value: Int?
}

/// Permissions and context share the left edge; the model control stays right.
/// Wrap the model onto a second row if the two sides cannot fit together.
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


/// A double-click on whatever it covers runs `action`; single clicks do nothing.
private struct DoubleClickCatcher: NSViewRepresentable {
    let action: () -> Void
    func makeNSView(context: Context) -> CatcherView { CatcherView() }
    func updateNSView(_ view: CatcherView, context: Context) { view.action = action }

    final class CatcherView: NSView {
        var action: (() -> Void)?
        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2 { action?() } else { super.mouseDown(with: event) }
        }
    }
}

/// Slim vertical dot rail along the left edge of the session transcript.
/// Each dot represents a prompt/response turn (oldest at top, newest at bottom):
/// hollow dots are earlier unloaded turns, filled dots are currently shown turns.
/// Hovering previews that turn's prompt; clicking loads all turns back to it and jumps there.
private struct TurnDotsRail: View {
    let turns: [RuntimeTurnSummary]
    let firstShownIndex: Int
    let loadingTurnID: UUID?
    let availableHeight: CGFloat
    let accent: Color
    let onSelect: (RuntimeTurnSummary) -> Void

    @State private var hoveredID: UUID? = nil

    private struct DotEntry: Identifiable {
        let number: Int // 1-based turn number
        let arrayIndex: Int
        let turn: RuntimeTurnSummary
        var id: UUID { turn.id }
    }

    private var firstShownTurnArrayIndex: Int {
        turns.firstIndex(where: { $0.index >= firstShownIndex }) ?? max(0, turns.count - 1)
    }

    private var entries: [DotEntry] {
        let maxDots = max(12, min(42, Int((max(240, availableHeight) - 120) / 11)))
        guard turns.count > maxDots else {
            return turns.enumerated().map { DotEntry(number: $0.offset + 1, arrayIndex: $0.offset, turn: $0.element) }
        }
        var picked = Set<Int>([0, turns.count - 1, firstShownTurnArrayIndex, max(0, firstShownTurnArrayIndex - 1)])
        let step = Double(turns.count - 1) / Double(maxDots - 1)
        for slot in 0..<maxDots {
            let idx = min(turns.count - 1, max(0, Int((Double(slot) * step).rounded())))
            picked.insert(idx)
        }
        return picked.sorted().map { DotEntry(number: $0 + 1, arrayIndex: $0, turn: turns[$0]) }
    }

    var body: some View {
        let shownStartIdx = firstShownTurnArrayIndex
        let list = entries
        let dotRowHeight: CGFloat = list.count > 28 ? 9 : 11
        VStack(spacing: 0) {
            ForEach(list) { entry in
                let isShown = entry.turn.index >= firstShownIndex
                let isHovered = hoveredID == entry.id
                let isLoading = loadingTurnID == entry.id
                let turnsToLoad = max(0, shownStartIdx - entry.arrayIndex)
                Button {
                    onSelect(entry.turn)
                } label: {
                    ZStack {
                        if isHovered || isLoading {
                            Circle()
                                .fill(accent.opacity(0.22))
                                .frame(width: 14, height: 14)
                        }
                        if isHovered || isLoading {
                            Circle()
                                .fill(accent)
                                .frame(width: 7.5, height: 7.5)
                        } else if isShown {
                            Circle()
                                .fill(Color.primary.opacity(0.48))
                                .frame(width: 5, height: 5)
                        } else {
                            Circle()
                                .strokeBorder(Color.primary.opacity(0.36), lineWidth: 1.15)
                                .frame(width: 5, height: 5)
                        }
                    }
                    .frame(width: 16, height: dotRowHeight)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("turnDot-\(entry.number)")
                .accessibilityLabel("Turn \(entry.number) of \(turns.count): \(entry.turn.preview)")
                .onHover { inside in
                    if inside {
                        hoveredID = entry.id
                    } else if hoveredID == entry.id {
                        hoveredID = nil
                    }
                }
                .overlay(alignment: .leading) {
                    if isHovered || isLoading {
                        hoverPreview(entry: entry, isShown: isShown, isLoading: isLoading, turnsToLoad: turnsToLoad)
                            .offset(x: 20)
                            .allowsHitTesting(false)
                    }
                }
            }
        }
        .padding(.vertical, 6)
        .background {
            Capsule()
                .fill(Color.primary.opacity(hoveredID != nil ? 0.06 : 0))
                .frame(width: 16)
        }
        .animation(.easeOut(duration: 0.12), value: hoveredID)
        .accessibilityIdentifier("turnDotsRail")
    }

    private func hoverPreview(entry: DotEntry, isShown: Bool, isLoading: Bool, turnsToLoad: Int) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text("Turn \(entry.number) of \(turns.count)")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 8)
                if isLoading {
                    Text("Loading…")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(accent)
                } else if !isShown {
                    Text("Load \(turnsToLoad) \(turnsToLoad == 1 ? "turn" : "turns")")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(accent)
                } else {
                    Text("Shown")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
            Text(entry.turn.preview)
                .font(.caption)
                .foregroundStyle(.primary)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(width: 240, alignment: .leading)
        .fixedSize(horizontal: true, vertical: true)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.14)))
        .shadow(color: .black.opacity(0.18), radius: 8, y: 2)
    }
}
