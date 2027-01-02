import Observation
import SwiftUI
import UIKit

/// Remote interactive viewer for the Mac's persistent headless `agent-browser`, proxied securely
/// through `chatterboxd` over home Wi-Fi or Tailscale using the phone's paired token.
///
/// Streams JPEG frames on demand only while open (long-poll with zero bytes on static pages) and
/// detaches immediately on dismiss so the Mac stops screencasting with zero idle overhead.
///
/// On an open Duo in portrait (flat or folded horizontally), switches into a laptop layout:
/// top half = browser window with live pointer, bottom half = full multi-touch Mac keyboard
/// and trackpad.
struct MobileAgentBrowserView: View {
    /// In the open session's place, beside the list and the rail, not over the whole screen.
    var beside = false
    @Environment(MobileStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.displayScale) private var displayScale

    @State private var status: Companion.BrowserStatus?
    /// Isolated live canvas state so incoming 15–30 fps frames and 60–120 Hz cursor moves
    /// re-render only `BrowserLiveCanvas`, never the 2,100-line browser chrome/sidebars/deck.
    @State private var canvas = BrowserLiveCanvasState()
    /// Non-observed gesture accumulators, throttles, and serialized action dispatcher.
    @State private var gestureScratch = BrowserGestureScratch()
    @State private var frameSeq = 0
    /// Optimistic tab selection while a `selectTab` / `newTab` round-trip is in flight, preventing
    /// the background frame poll or 3s status sync from snapping back to the previous tab.
    @State private var pendingTabID: String?
    /// A link is being opened: nothing else sets the page's size meanwhile.
    @State private var followingLink = false
    @State private var linkNumber = 0
    /// The tab a link opened stays as it was left: fitting it to the phone doesn't reload it.
    @State private var keepsPage = false
    @State private var viewportSize = CGSize(width: 1440, height: 960)
    @State private var urlDraft = ""
    @FocusState private var urlFocused: Bool

    @State private var tabsExpanded = false
    @State private var tabManager: BrowserTabManager.Section?
    @AppStorage("mobileAgentBrowserScopeOnly") private var sessionOnly = false
    /// Tab groups opened or closed by hand; untouched ones follow BrowserTabListLayout.isOpen.
    @State private var groupOpenChoice: [String: Bool] = [:]
    @State private var foldChoice: Bool?
    @State private var renamingGroup: Companion.BrowserTabGroup?
    @State private var groupNameDraft = ""
    @State private var creatingGroupForTab: Companion.BrowserTab?
    @State private var showingNewGroupAlert = false
    @State private var newGroupName = ""
    /// Requests mobile websites (iPhone UA, touch, mobile CSS width) by default on iOS/Duo; toggleable to Desktop.
    @AppStorage("mobileAgentBrowserMobileSite") private var mobileSiteMode = true
    @State private var viewportContainerSize: CGSize = .zero
    @State private var lastSentViewport: String?
    @State private var viewportSyncTask: Task<Void, Never>?
    @State private var showingKeyboardBar = false
    @State private var pageTyping = BrowserPageTyping()

    // Portrait Duo laptop deck state (division comes from the single root-window probe)
    @Environment(\.foldDivision) private var division
    @State private var deckEnabled = true
    @State private var showingSystemInput = false
    @State private var leftMouseHeld = false
    @State private var trackpadHintDismissed = false

    @State private var starting = false
    @State private var errorMessage: String?
    @State private var toastText: String?
    @State private var savingLoginPrompt: Companion.BrowserPendingLogin?
    @State private var locallyDismissedLoginID: UUID?

    // Touch zoom/pan state (1× = aspect-fit full page; >1× = zoomed for precise taps on small UI)
    @State private var zoomScale: CGFloat = 1
    @State private var baseZoomScale: CGFloat = 1
    @State private var panOffset: CGSize = .zero
    @State private var basePanOffset: CGSize = .zero
    @State private var dismissDragY: CGFloat = 0

    private var isRunning: Bool { status?.isRunning == true }
    private var activeTabID: String? {
        if let pending = pendingTabID, pending != "__new__" { return pending }
        return status?.selectedTabID
    }
    private var sessionTitle: String {
        let base: String = {
            if let id = store.agentBrowserChatID,
               let chat = store.chatList?.groups.flatMap(\.chats).first(where: { $0.id == id }) {
                return chat.worktreeBranch ?? chat.project ?? chat.title
            }
            return "Agent Browser"
        }()
        if let hosts = store.hosts, hosts.paired.count > 1 {
            return "\(base) · \(store.computerLabel)"
        }
        return base
    }

    private var browserGroups: [Companion.BrowserTabGroup] { status?.groups ?? [] }

    private var activeSessionGroup: Companion.BrowserTabGroup? {
        guard let sid = store.agentBrowserChatID?.uuidString.lowercased() else { return nil }
        return browserGroups.first { $0.sessionID?.lowercased() == sid }
    }

    private func displayName(for group: Companion.BrowserTabGroup) -> String {
        if (group.name.isEmpty || group.name == "Session"),
           let sidStr = group.sessionID, let sid = UUID(uuidString: sidStr),
           let chat = store.chatList?.groups.flatMap(\.chats).first(where: { $0.id == sid }) {
            return chat.worktreeBranch ?? chat.project ?? chat.title
        }
        return group.name
    }

    var body: some View {
        GeometryReader { outer in
            let insets = outer.safeAreaInsets
            let totalW = outer.size.width
            let totalH = outer.size.height
            let fold = horizontalDivision(in: outer.size)
            let isPortraitDuo = !beside && (fold != nil || (sizeClass == .regular && totalH > totalW))
            let showDeck = isPortraitDuo && deckEnabled && !urlFocused && !showingSystemInput
            let regularFullBleed = sizeClass == .regular
            // `outer` is already shorter by the keyboard, and `insets.bottom` is then its height:
            // taking it off again left the page no room at all on the closed Duo.
            let keyboardUp = insets.bottom >= 120
            let bottomInset = keyboardUp ? 0 : insets.bottom
            let cameras = cameraAreas(outer)
            // Typing leaves the page its size and shows the part being typed in (BrowserLiveCanvas).
            let typing = keyboardUp || showingKeyboardBar || showingSystemInput
            // Fill the screen edge to edge (including across the Duo's trailing rail strip) and
            // hide the status bar, while keeping top header controls clear of rounded corners and
            // any hardware camera cutout.
            let topPad: CGFloat = regularFullBleed ? 8 : max(8, insets.top + 2)
            let titleRowHeight: CGFloat = 28
            let headerHeight: CGFloat = topPad + titleRowHeight + 36
            let headerCamera = Self.clearance(of: cameras, from: topPad, to: headerHeight, width: totalW)
            let bottomCamera = Self.clearance(of: cameras, from: totalH - bottomInset - Self.bottomBarHeight, to: totalH, width: totalW)
            let leadingPad: CGFloat = max(regularFullBleed ? 14 : 8, insets.leading, headerCamera.leading)
            let trailingPad: CGFloat = beside ? 14 : max(regularFullBleed
                ? max(insets.top >= 40 ? 64 : 14, insets.trailing)
                : max(10, insets.trailing), headerCamera.trailing)
            let titleSidePad = min(max(leadingPad, trailingPad), totalW * 0.22)
            let bottomLeadingPad: CGFloat = max(insets.leading >= 40 ? 14 : max(10, insets.leading), bottomCamera.leading)
            let bottomTrailingPad: CGFloat = max(insets.trailing >= 40 ? 14 : max(10, insets.trailing), bottomCamera.trailing)
            let restingPage: CGFloat = abs(viewportContainerSize.width - totalW) < 2
                ? viewportContainerSize.height
                : totalH + (keyboardUp ? insets.bottom : 0) - headerHeight - 2 - Self.bottomBarHeight
            let deckBottomPad = max(10, insets.bottom * 0.45)
            // A phone on its side has no room for the address too.
            let short = keyboardUp && !urlFocused && !isPortraitDuo && totalH - headerHeight < 240

            VStack(spacing: 0) {
                if !short {
                    VStack(spacing: 0) {
                        sessionTitleBar(topPadding: topPad, leadingPadding: titleSidePad, trailingPadding: titleSidePad)
                            .frame(height: topPad + titleRowHeight, alignment: .bottom)
                        topBar(
                            laptopMode: isPortraitDuo,
                            deckShown: showDeck,
                            leadingPadding: leadingPad,
                            trailingPadding: trailingPad
                        )
                        .frame(height: 36, alignment: .center)
                    }
                    .frame(height: headerHeight, alignment: .top)
                    .background(Color(uiColor: .secondarySystemBackground))
                    Divider()
                }

                if showDeck {
                    let availableH = max(240, outer.size.height - headerHeight - 1)
                    let browserH: CGFloat = {
                        if let fold {
                            return max(160, fold.minY - headerHeight)
                        }
                        return availableH * 0.50
                    }()

                    tabbedViewport(alignTop: true, leadingInset: insets.leading)
                        .frame(height: browserH)

                    if let fold, fold.height > 0 {
                        Color.black
                            .frame(height: fold.height)
                            .accessibilityHidden(true)
                    } else {
                        Rectangle()
                            .fill(Color.white.opacity(0.12))
                            .frame(height: 1)
                    }

                    laptopDeck(totalHeight: outer.size.height, bottomPadding: deckBottomPad)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    tabbedViewport(alignTop: false, leadingInset: insets.leading, pageHeight: typing && !isPortraitDuo ? restingPage : nil)
                    if showingSystemInput || showingKeyboardBar {
                        Divider()
                        keyboardInputBar
                    }
                    if isPortraitDuo {
                        Color.clear.frame(height: bottomInset)
                    } else if !keyboardUp { // its room goes to the page while typing
                        Divider()
                        bottomBar(leadingPadding: bottomLeadingPad, trailingPadding: bottomTrailingPad)
                            .padding(.bottom, bottomInset)
                            .background(Color(uiColor: .secondarySystemBackground))
                    }
                }
            }
            .background(Color(uiColor: .systemBackground))
            .offset(y: dismissDragY)
            .background(Color.black.opacity(max(0, 1 - Double(dismissDragY / 420))).ignoresSafeArea())
        }
        .ignoresSafeArea(.container, edges: beside ? .vertical : .all)
        .statusBarHidden(!beside)
        .task(id: scenePhase == .active) {
            guard scenePhase == .active else {
                lastSentViewport = nil
                await store.browserDetach()
                return
            }
            lastSentViewport = nil
            await runSessionLoop()
        }
        .onDisappear {
            viewportSyncTask?.cancel()
            viewportSyncTask = nil
            lastSentViewport = nil
            // Still open, only at its other size (or in another tab): that one carries on.
            if let hosts = store.hosts, hosts.agentBrowserPresentation?.store === store { return }
            store.agentBrowserChatID = nil
            store.agentBrowserLink = nil
            store.agentBrowserLinkedTab = nil
            Task { await store.browserDetach() }
        }
        .onChange(of: store.agentBrowserLink) { _, link in
            guard let link, scenePhase == .active else { return }
            store.agentBrowserLink = nil
            Task { await follow(link) }
        }
        .onChange(of: urlFocused) { _, focused in
            if focused { canvas.shift = nil; canvas.focusY = nil }
        }
        .onChange(of: "\(activeTabID ?? "") \(status?.currentURL ?? "")") { canvas.lastTap = nil }
        .onChange(of: activeTabID) { pageTyping.forget() }
        .onChange(of: status?.currentURL ?? "") { _, next in
            if !urlFocused, !next.isEmpty { urlDraft = next }
        }
        .alert("Rename Tab Group", isPresented: Binding(get: { renamingGroup != nil }, set: { if !$0 { renamingGroup = nil } })) {
            TextField("Group name", text: $groupNameDraft)
            Button("Save") {
                if let g = renamingGroup {
                    sendAction(.init(kind: "renameGroup", groupID: g.id, name: groupNameDraft))
                }
                renamingGroup = nil
            }
            Button("Cancel", role: .cancel) { renamingGroup = nil }
        }
        .alert("New Tab Group", isPresented: $showingNewGroupAlert) {
            TextField("Group name", text: $newGroupName)
            Button("Create") {
                let name = newGroupName.trimmingCharacters(in: .whitespacesAndNewlines)
                sendAction(.init(kind: "createGroup", tabID: creatingGroupForTab?.id, name: name.isEmpty ? "Tab Group" : name))
                creatingGroupForTab = nil
                newGroupName = ""
            }
            Button("Cancel", role: .cancel) {
                creatingGroupForTab = nil
                newGroupName = ""
            }
        }
        .sheet(item: $tabManager, onDismiss: { Task { await loadStatus() } }) { section in
            BrowserTabManager(section: section, send: { request in
                var request = request
                request.current = activeTabID
                return try await store.browserLibrary(request)
            }, select: { row in
                tabsExpanded = false
                if row.saved != nil, let id = row.groupID {
                    sendAction(.init(kind: "restoreGroup", groupID: id))
                } else {
                    selectBrowserTab(.init(id: row.id, title: row.title, url: row.url))
                }
            })
        }
        .sheet(item: $savingLoginPrompt) { prompt in
            MobileBrowserSaveSecretSheet(
                prompt: prompt,
                activeChatID: store.agentBrowserChatID,
                onSaved: { updatedStatus, message in
                    if let updatedStatus { status = updatedStatus }
                    locallyDismissedLoginID = prompt.id
                    showToast(message)
                },
                onDismissPrompt: { neverForSite in
                    dismissPendingLogin(prompt, neverForSite: neverForSite)
                }
            )
            .environment(store)
        }
    }

    private func close() {
        if beside { store.hosts?.dismissAgentBrowser() } else { dismiss() }
    }

    private static let bottomBarHeight: CGFloat = 46

    /// Where iOS says the camera is. Its safe area leaves the closed Duo's camera out.
    private func cameraAreas(_ outer: GeometryProxy) -> [CGRect] {
        guard #available(iOS 27.1, *) else { return [] }
        return outer.reservedRegions(kind: .occlusion).filter(\.isActive).map(\.frame)
    }

    /// How far in from each side a bar between two heights starts, to have its buttons beside the camera.
    private static func clearance(of cameras: [CGRect], from top: CGFloat, to bottom: CGFloat, width: CGFloat) -> (leading: CGFloat, trailing: CGFloat) {
        var sides: (leading: CGFloat, trailing: CGFloat) = (0, 0)
        for camera in cameras where camera.maxY > top && camera.minY < bottom && camera.width < width * 0.4 {
            if camera.midX < width / 3 { sides.leading = max(sides.leading, camera.maxX + 4) }
            else if camera.midX > width * 2 / 3 { sides.trailing = max(sides.trailing, width - camera.minX + 4) }
        }
        return sides
    }

    private func horizontalDivision(in size: CGSize) -> CGRect? {
        guard let division, division.width > division.height,
              division.minY > 120, division.maxY < size.height - 120 else { return nil }
        return division
    }

    // MARK: - Top Bar

    private func sessionTitleBar(topPadding: CGFloat, leadingPadding: CGFloat, trailingPadding: CGFloat) -> some View {
        VStack(spacing: 3) {
            Capsule()
                .fill(Color.white.opacity(0.35))
                .frame(width: 34, height: 3.5)
            Text(sessionTitle)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, topPadding)
        .padding(.bottom, 2)
        .padding(.leading, leadingPadding)
        .padding(.trailing, trailingPadding)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel(sessionTitle)
        .accessibilityHint("Swipe down to close Agent Browser")
        .accessibilityIdentifier("browser-session-title")
        .gesture(
            DragGesture(minimumDistance: 6)
                .onChanged { value in
                    dismissDragY = max(0, value.translation.height)
                }
                .onEnded { value in
                    if value.translation.height > 75 || value.predictedEndTranslation.height > 140 {
                        close()
                    } else {
                        withAnimation(.snappy(duration: 0.22)) { dismissDragY = 0 }
                    }
                }
        )
    }

    private func topBar(laptopMode: Bool, deckShown: Bool, leadingPadding: CGFloat, trailingPadding: CGFloat) -> some View {
        HStack(spacing: laptopMode ? 5 : 8) {
            Button {
                close()
            } label: {
                Image(systemName: "xmark")
                    .font(.body.weight(.semibold))
                    .frame(width: 30, height: 30)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Close Agent Browser")

            if let hosts = store.hosts, hosts.browserFitsBeside {
                Button { hosts.browserBeside = !beside } label: {
                    Image(systemName: beside ? "arrow.up.left.and.arrow.down.right" : "sidebar.left")
                        .font(.body)
                        .frame(width: 28, height: 30)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(beside ? "Full Screen" : "Show Beside Sessions")
                .accessibilityIdentifier("browser-size")
            }

            if laptopMode {
                Button { sendAction(.init(kind: "back", tabID: activeTabID)) } label: {
                    Image(systemName: "chevron.left").font(.body).frame(width: 26, height: 30)
                }
                .disabled(!(status?.canGoBack ?? false) || !isRunning)
                .accessibilityLabel("Back")

                Button { sendAction(.init(kind: "forward", tabID: activeTabID)) } label: {
                    Image(systemName: "chevron.right").font(.body).frame(width: 26, height: 30)
                }
                .disabled(!(status?.canGoForward ?? false) || !isRunning)
                .accessibilityLabel("Forward")
            }

            HStack(spacing: 6) {
                Image(systemName: urlDraft.hasPrefix("https://") ? "lock.fill" : "globe")
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.75))
                TextField("URL or search…", text: $urlDraft)
                    .font(.subheadline)
                    .foregroundStyle(.white)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .submitLabel(.go)
                    .focused($urlFocused)
                    .onSubmit {
                        urlFocused = false
                        let target = urlDraft
                        sendAction(.init(kind: "navigate", tabID: activeTabID, url: target))
                    }
                if urlFocused, !urlDraft.isEmpty {
                    Button { urlDraft = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.white.opacity(0.7))
                    }
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(Color(uiColor: .secondarySystemFill), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .disabled(!isRunning)

            Button {
                mobileSiteMode.toggle()
                keepsPage = false   // The other site only comes with a reload.
                showToast(mobileSiteMode ? "Mobile site" : "Desktop site")
                scheduleViewportSync(immediate: true)
            } label: {
                Image(systemName: mobileSiteMode ? "iphone" : "desktopcomputer")
                    .font(.body)
                    .frame(width: 28, height: 30)
            }
            .disabled(!isRunning)
            .accessibilityLabel(mobileSiteMode ? "Switch to Desktop Site" : "Switch to Mobile Site")
            .accessibilityIdentifier("browser-viewport-mode")

            Button {
                sendAction(.init(kind: "reload", tabID: activeTabID))
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.body)
                    .frame(width: 28, height: 30)
            }
            .disabled(!isRunning)
            .accessibilityLabel("Reload")

            Menu {
                let sites = status?.savedSites ?? []
                if sites.isEmpty {
                    Text("No saved sites")
                } else {
                    ForEach(sites) { site in
                        Button(site.name) {
                            sendAction(.init(kind: "navigate", tabID: activeTabID, url: site.url))
                        }
                    }
                    Divider()
                    Menu("Open in New Tab") {
                        ForEach(sites) { site in
                            Button(site.name) {
                                sendAction(.init(kind: "newTab", url: site.url))
                            }
                        }
                    }
                }
            } label: {
                Image(systemName: "bookmark")
                    .font(.body)
                    .frame(width: 28, height: 30)
            }
            .disabled(!isRunning)
            .accessibilityLabel("Saved Sites")

            if laptopMode {
                Button { tabsExpanded.toggle() } label: {
                    ZStack {
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .strokeBorder(.white, lineWidth: 1.5)
                            .frame(width: 20, height: 20)
                        Text("\(max(0, status?.tabs.count ?? 0))")
                            .font(.system(size: 10, weight: .bold).monospacedDigit())
                    }
                    .frame(width: 28, height: 30)
                }
                .disabled(!isRunning)
                .accessibilityLabel("Tabs")
                .accessibilityIdentifier("browser-tabs-toggle")

                Button {
                    urlFocused = false
                    showingSystemInput = false
                    withAnimation(.snappy(duration: 0.2)) {
                        deckEnabled.toggle()
                    }
                } label: {
                    Image(systemName: deckShown ? "keyboard.chevron.compact.down" : "keyboard")
                        .font(.body)
                        .foregroundStyle(.white)
                        .frame(width: 28, height: 30)
                }
                .accessibilityLabel(deckShown ? "Hide keyboard and trackpad" : "Show keyboard and trackpad")
            }
        }
        .foregroundStyle(.white)
        .tint(.white)
        .padding(.leading, leadingPadding)
        .padding(.trailing, trailingPadding)
        .padding(.bottom, 4)
    }

    // MARK: - Viewport

    private func viewportArea(alignTop: Bool, pageHeight: CGFloat?) -> some View {
        ZStack {
            Color(white: 0.08)

            if starting {
                VStack(spacing: 12) {
                    ProgressView().tint(.white)
                    Text("Starting headless Chrome on Mac…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            } else if let errorMessage, !isRunning {
                ContentUnavailableView {
                    Label("Agent Browser Unavailable", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(errorMessage)
                } actions: {
                    Button("Retry") { Task { await loadStatus() } }
                        .buttonStyle(.bordered)
                }
            } else if status != nil, !isRunning {
                ContentUnavailableView {
                    Label("Agent Browser is Stopped", systemImage: "globe")
                } description: {
                    Text("Start the isolated headless Chrome session on your Mac. Your personal Chrome and logins stay untouched.")
                } actions: {
                    Button("Start Browser on Mac") { startBrowser() }
                        .buttonStyle(.borderedProminent)
                }
            } else {
                BrowserLiveCanvas(
                    canvas: canvas,
                    viewportSize: viewportSize,
                    alignTop: alignTop,
                    pageHeight: pageHeight,
                    zoomScale: zoomScale,
                    panOffset: panOffset,
                    leftMouseHeld: leftMouseHeld,
                    isRunning: isRunning,
                    onContainerSizeChange: { updateViewportContainer($0) },
                    onRunningChanged: { running in
                        if running {
                            lastSentViewport = nil
                            scheduleViewportSync(immediate: true)
                        }
                    },
                    onDragChanged: { value, place in handleDragChanged(value, place: place) },
                    onDragEnded: { value, place in handleDragEnded(value, place: place) },
                    onPinchChanged: { value in
                        gestureScratch.pinched = true
                        zoomScale = min(3.5, max(1.0, baseZoomScale * value))
                        if zoomScale <= 1.02 { panOffset = .zero }
                    },
                    onPinchEnded: {
                        if zoomScale <= 1.05 {
                            withAnimation(.easeOut(duration: 0.15)) {
                                zoomScale = 1
                                panOffset = .zero
                            }
                        }
                        baseZoomScale = zoomScale
                        basePanOffset = panOffset
                    }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                if zoomScale > 1.05 {
                    VStack {
                        HStack {
                            Spacer()
                            Button {
                                withAnimation(.easeOut(duration: 0.15)) {
                                    zoomScale = 1
                                    baseZoomScale = 1
                                    panOffset = .zero
                                    basePanOffset = .zero
                                }
                            } label: {
                                Text("\(String(format: "%.1f", zoomScale))× · Reset")
                                    .font(.caption2.weight(.semibold))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(.ultraThinMaterial, in: Capsule())
                            }
                            .padding(10)
                        }
                        Spacer()
                    }
                }
            }

            if let pendingLogin = status?.pendingLogin,
               pendingLogin.id != locallyDismissedLoginID,
               savingLoginPrompt == nil {
                VStack {
                    HStack(spacing: 10) {
                        Image(systemName: "key.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Color.accentColor)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(pendingLogin.isUpdate
                                 ? "Update \(pendingLogin.suggestedName) in Secrets?"
                                 : "Save \(pendingLogin.suggestedName) to Secrets?")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            if !pendingLogin.username.isEmpty {
                                Text(pendingLogin.username)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        Spacer(minLength: 4)
                        Button("Not Now") {
                            dismissPendingLogin(pendingLogin, neverForSite: false)
                        }
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        Button("Save…") {
                            urlFocused = false
                            showingKeyboardBar = false
                            showingSystemInput = false
                            savingLoginPrompt = pendingLogin
                        }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.borderedProminent)
                        .controlSize(.mini)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.14), lineWidth: 1)
                    )
                    .shadow(color: .black.opacity(0.35), radius: 12, y: 4)
                    .padding(.horizontal, 12)
                    .padding(.top, 10)
                    Spacer()
                }
                .transition(.move(edge: .top).combined(with: .opacity))
            }

            if let toastText {
                VStack {
                    Text(toastText)
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(.top, 10)
                    Spacer()
                }
                .allowsHitTesting(false)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Portrait Duo Laptop Deck (Native-Size Keyboard + Small Trackpad)

    private func laptopDeck(totalHeight: CGFloat, bottomPadding: CGFloat) -> some View {
        GeometryReader { deckGeo in
            let stripH: CGFloat = 30
            // Match the exact measured native iOS Duo keyboard height (505 / 2000 = 25.25% of screen height).
            let nativeKeyboardH = totalHeight * 0.253
            let minTrackpadH: CGFloat = 104
            let availableForKeyboard = max(180, deckGeo.size.height - stripH - bottomPadding - 16 - minTrackpadH)
            let keyboardH = min(nativeKeyboardH, availableForKeyboard)
            let trackpadW = min(deckGeo.size.width - 28, max(320, deckGeo.size.width * 0.72))

            VStack(spacing: 8) {
                deckUtilityBar
                    .frame(height: stripH)

                MultiTouchKeyboardView(
                    enabled: isRunning,
                    onKey: { event in handleDeckKey(event) },
                    onDictate: { showingSystemInput = true }
                )
                .frame(maxWidth: .infinity)
                .frame(height: keyboardH)

                BrowserTrackpadView(
                    enabled: isRunning,
                    showHint: !trackpadHintDismissed,
                    isHoldingLeft: leftMouseHeld,
                    onMove: { delta in handleTrackpadMove(delta) },
                    onTouchDown: { gestureScratch.pointerAtTouch = canvas.cursorCDP },
                    onTap: { clicks in handleTrackpadTap(clickCount: clicks) },
                    onRightClick: { handleTrackpadRightClick() },
                    onScroll: { delta in handleTrackpadScroll(delta) },
                    onLeftButtonChanged: { down in handleTrackpadLeftButton(down: down) }
                )
                .frame(width: trackpadW)
                .frame(maxHeight: .infinity)
                .padding(.bottom, bottomPadding)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(white: 0.095))
        }
    }

    private var deckUtilityBar: some View {
        HStack(spacing: 5) {
            deckPill("Copy", icon: "doc.on.doc") { copyFromPage() }
            deckPill("Paste", icon: "doc.on.clipboard") { pasteToPage() }
            deckPill("Select All", icon: nil) {
                sendAction(.init(kind: "selectAll", tabID: activeTabID))
            }
            deckPill("Undo", icon: "arrow.uturn.backward") {
                sendAction(.init(kind: "key", tabID: activeTabID, key: "z", code: "KeyZ", vk: 90, modifiers: 4, commands: ["undo"]))
            }

            Spacer(minLength: 4)

            deckPill("Esc", icon: nil) {
                sendAction(.init(kind: "key", tabID: activeTabID, key: "Escape", code: "Escape", vk: 27))
            }
            deckIconPill("arrow.left", label: "Left") {
                sendAction(.init(kind: "key", tabID: activeTabID, key: "ArrowLeft", code: "ArrowLeft", vk: 37))
            }
            deckIconPill("arrow.up", label: "Up") {
                sendAction(.init(kind: "key", tabID: activeTabID, key: "ArrowUp", code: "ArrowUp", vk: 38))
            }
            deckIconPill("arrow.down", label: "Down") {
                sendAction(.init(kind: "key", tabID: activeTabID, key: "ArrowDown", code: "ArrowDown", vk: 40))
            }
            deckIconPill("arrow.right", label: "Right") {
                sendAction(.init(kind: "key", tabID: activeTabID, key: "ArrowRight", code: "ArrowRight", vk: 39))
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 4)
        .disabled(!isRunning)
    }

    private func deckPill(_ title: String, icon: String?, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if let icon { Image(systemName: icon).font(.system(size: 11, weight: .medium)) }
                Text(title).font(.system(size: 11.5, weight: .medium))
            }
            .foregroundStyle(Color.white.opacity(0.86))
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(Color.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private func deckIconPill(_ symbol: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Color.white.opacity(0.86))
                .frame(width: 26, height: 24)
                .background(Color.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    // MARK: - Keyboard & Quick Keys Bar (Compact / System AutoFill Fallback)

    /// Goes with iOS's keyboard: the field it types into, and the keys it hasn't got.
    private var keyboardInputBar: some View {
        HStack(spacing: 8) {
            BrowserTypingField(typing: pageTyping, onPaste: pasteToPage)
                .frame(height: 30)
                .overlay(alignment: .leading) {
                    HStack(spacing: 5) {
                        Image(systemName: pageTyping.preview == nil ? "keyboard" : "waveform").font(.caption)
                        Text(pageTyping.preview ?? "Types on the page")
                            .font(.caption)
                            .lineLimit(1)
                            .truncationMode(pageTyping.preview == nil ? .tail : .head)
                    }
                    .foregroundStyle(pageTyping.preview == nil ? .secondary : .primary)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
                .padding(.horizontal, 10)
                .frame(maxWidth: pageTyping.preview == nil ? 150 : .infinity)
                .background(Color(uiColor: .secondarySystemFill), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .onAppear {
                    pageTyping.send = { typeOnPage($0) }
                }
                .onDisappear { pageTyping.reset() }

            if pageTyping.preview == nil {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        quickKeyButton("Paste", icon: "doc.on.clipboard") { pasteToPage() }
                        quickKeyButton("Tab", icon: "arrow.right.to.line") {
                            sendAction(.init(kind: "key", tabID: activeTabID, key: "Tab", code: "Tab", vk: 9))
                        }
                        quickKeyButton("Esc", icon: nil) {
                            sendAction(.init(kind: "key", tabID: activeTabID, key: "Escape", code: "Escape", vk: 27))
                        }
                        quickKeyButton("Select All", icon: nil) {
                            sendAction(.init(kind: "selectAll", tabID: activeTabID))
                        }
                        quickKeyButton("Copy", icon: "doc.on.doc") { copyFromPage() }
                    }
                }
                .frame(maxWidth: .infinity)
                .clipped() // on the Duo it would run on under Done
            }

            Button("Done") {
                pageTyping.reset()
                showingSystemInput = false
                showingKeyboardBar = false
            }
            .font(.subheadline.weight(.medium))
            .fixedSize()
            .accessibilityIdentifier("browser-typing-done")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color(uiColor: .secondarySystemBackground))
    }

    private func quickKeyButton(_ title: String, icon: String?, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if let icon { Image(systemName: icon).font(.caption2) }
                Text(title).font(.caption.weight(.medium))
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    // MARK: - Bottom Bar (Compact / Landscape)

    private func bottomBar(leadingPadding: CGFloat, trailingPadding: CGFloat) -> some View {
        HStack {
            Button { sendAction(.init(kind: "back", tabID: activeTabID)) } label: {
                Image(systemName: "chevron.left").frame(width: 40, height: 34)
            }
            .disabled(!(status?.canGoBack ?? false) || !isRunning)

            Button { sendAction(.init(kind: "forward", tabID: activeTabID)) } label: {
                Image(systemName: "chevron.right").frame(width: 40, height: 34)
            }
            .disabled(!(status?.canGoForward ?? false) || !isRunning)

            Spacer()

            Button {
                if !showingKeyboardBar { showWhereTyping() }
                withAnimation(.snappy(duration: 0.2)) {
                    showingKeyboardBar.toggle()
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "keyboard")
                    Text("Type / Paste").font(.caption.weight(.medium))
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 6)
                .background(
                    showingKeyboardBar ? Color.white.opacity(0.22) : Color(uiColor: .tertiarySystemFill),
                    in: Capsule()
                )
                .foregroundStyle(.white)
            }
            .buttonStyle(.plain)
            .disabled(!isRunning)

            Spacer()

            Button {
                sendAction(.init(kind: "scroll", tabID: activeTabID, x: Double(viewportSize.width / 2), y: Double(viewportSize.height / 2), deltaX: 0, deltaY: -360))
            } label: {
                Image(systemName: "arrow.up").frame(width: 34, height: 34)
            }
            .disabled(!isRunning)

            Button {
                sendAction(.init(kind: "scroll", tabID: activeTabID, x: Double(viewportSize.width / 2), y: Double(viewportSize.height / 2), deltaX: 0, deltaY: 360))
            } label: {
                Image(systemName: "arrow.down").frame(width: 34, height: 34)
            }
            .disabled(!isRunning)

            Button { tabsExpanded.toggle() } label: {
                ZStack {
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .strokeBorder(.white, lineWidth: 1.5)
                        .frame(width: 22, height: 22)
                    Text("\(max(0, status?.tabs.count ?? 0))")
                        .font(.system(size: 11, weight: .bold).monospacedDigit())
                }
                .frame(width: 38, height: 34)
            }
            .disabled(!isRunning)
            .accessibilityLabel("Tabs")
            .accessibilityIdentifier("browser-tabs-toggle")
        }
        .foregroundStyle(.white)
        .tint(.white)
        .padding(.leading, leadingPadding)
        .padding(.trailing, trailingPadding)
        .padding(.vertical, 6)
        .background(Color(uiColor: .secondarySystemBackground))
    }

    // MARK: - Full-width viewport + slide-over tabs drawer

    private func tabbedViewport(alignTop: Bool, leadingInset: CGFloat = 0, pageHeight: CGFloat? = nil) -> some View {
        GeometryReader { area in
            ZStack(alignment: .leading) {
                viewportArea(alignTop: alignTop, pageHeight: pageHeight)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                if tabsExpanded {
                    Color.black.opacity(0.32)
                        .onTapGesture {
                            withAnimation(.snappy(duration: 0.2)) { tabsExpanded = false }
                        }
                    tabRail(expanded: true, overlay: true, leadingInset: leadingInset)
                        .frame(width: min(272, max(220, area.size.width * 0.72)))
                        .shadow(color: .black.opacity(0.35), radius: 12, x: 4, y: 0)
                        .transition(.move(edge: .leading))
                }
            }
            .animation(.snappy(duration: 0.2), value: tabsExpanded)
        }
    }

    private func updateViewportContainer(_ size: CGSize) {
        guard size.width >= 120, size.height >= 120 else { return }
        if abs(viewportContainerSize.width - size.width) < 2,
           abs(viewportContainerSize.height - size.height) < 2 {
            return
        }
        viewportContainerSize = size
        scheduleViewportSync(immediate: lastSentViewport == nil)
    }

    /// Computes CSS pixel dimensions that match the container's exact aspect ratio so the page
    /// fills 100% of the width and height with zero letterboxing, while keeping a mobile CSS width
    /// when Mobile Site mode is active.
    private func targetViewportSpec(for container: CGSize, mobile: Bool) -> Companion.BrowserViewportRequest? {
        guard container.width >= 120, container.height >= 120 else { return nil }
        let ratio = container.height / container.width
        if mobile {
            let maxMobileWidth: CGFloat = container.height >= container.width ? 480 : 560
            let cssW = Int(min(container.width, maxMobileWidth).rounded())
            let cssH = max(240, Int((CGFloat(cssW) * ratio).rounded()))
            let dpr = Double(min(3.0, max(2.0, displayScale)))
            return Companion.BrowserViewportRequest(
                width: max(280, cssW),
                height: min(2200, cssH),
                mobile: true,
                deviceScaleFactor: dpr,
                reloadIfModeChanged: true
            )
        } else {
            let cssW = 1280
            let cssH = max(480, Int((CGFloat(cssW) * ratio).rounded()))
            return Companion.BrowserViewportRequest(
                width: cssW,
                height: min(2200, cssH),
                mobile: false,
                deviceScaleFactor: 2.0,
                reloadIfModeChanged: true
            )
        }
    }

    private func scheduleViewportSync(immediate: Bool = false) {
        guard isRunning, !followingLink, var spec = targetViewportSpec(for: viewportContainerSize, mobile: mobileSiteMode) else { return }
        let dprKey = Int(((spec.deviceScaleFactor ?? 2.0) * 10).rounded())
        let key = "\(spec.width)x\(spec.height)@\(dprKey)\(spec.mobile ? "m" : "d")"
        guard key != lastSentViewport else { return }
        viewportSyncTask?.cancel()
        viewportSyncTask = Task { @MainActor in
            if !immediate {
                try? await Task.sleep(for: .milliseconds(120))
            }
            guard !Task.isCancelled, isRunning, !followingLink else { return }
            lastSentViewport = key
            let linked = activeTabID != nil && activeTabID == store.agentBrowserLinkedTab
            if linked, keepsPage { spec.reloadIfModeChanged = false }
            viewportSize = CGSize(width: spec.width, height: spec.height)
            canvas.cursorCDP = CGPoint(
                x: min(max(0, canvas.cursorCDP.x), viewportSize.width),
                y: min(max(0, canvas.cursorCDP.y), viewportSize.height)
            )
            do {
                let resp = try await store.browserSetViewport(spec)
                if let next = resp.status, next != status, !followingLink { status = next }
                if linked { keepsPage = true }
            } catch {
                lastSentViewport = nil
            }
        }
    }

    private func tabRail(expanded: Bool, overlay: Bool = false, leadingInset: CGFloat = 0) -> some View {
        let allTabs = status?.tabs ?? []
        let tabsByID = Dictionary(uniqueKeysWithValues: allTabs.map { ($0.id, $0) })
        let liveGroups = BrowserTabListLayout.ordered(browserGroups, activeSessionID: store.agentBrowserChatID)
        let restorableGroups = browserGroups.filter { $0.isRestorable }
        let looseTabs = BrowserTabListLayout.looseTabIDs(allTabs.map(\.id), groups: browserGroups).compactMap { tabsByID[$0] }

        return VStack(spacing: 6) {
            Button { tabsExpanded.toggle() } label: {
                HStack {
                    Image(systemName: expanded ? "sidebar.left" : "sidebar.leading")
                    if expanded { Text("Tabs").font(.subheadline.weight(.semibold)); Spacer() }
                }
                .frame(maxWidth: .infinity, minHeight: 40)
                .contentShape(Rectangle())
            }
            .accessibilityLabel(expanded ? "Collapse tabs" : "Expand tabs")
            .accessibilityIdentifier("browser-tabs-expand")

            if expanded {
                HStack(spacing: 8) {
                    Button { tabManager = .tabs } label: { Label("Search", systemImage: "magnifyingglass") }
                        .accessibilityIdentifier("browser-tab-search")
                    Spacer()
                    Button { tabManager = .cleanup } label: { Label("Clean Up", systemImage: "sparkles") }
                        .accessibilityIdentifier("browser-tab-cleanup")
                }
                .font(.subheadline.weight(.medium))
                .padding(.horizontal, 8).frame(minHeight: 40)
            }

            if expanded, store.agentBrowserChatID != nil {
                HStack(spacing: 2) {
                    Button { sessionOnly = true } label: {
                        Text("This Session")
                            .font(.caption.weight(sessionOnly ? .semibold : .regular))
                            .foregroundStyle(sessionOnly ? .white : .white.opacity(0.65))
                            .frame(maxWidth: .infinity, minHeight: 30)
                            .background(sessionOnly ? Color.white.opacity(0.18) : .clear, in: Capsule())
                    }
                    Button { sessionOnly = false } label: {
                        Text("All (\(allTabs.count))")
                            .font(.caption.weight(!sessionOnly ? .semibold : .regular))
                            .foregroundStyle(!sessionOnly ? .white : .white.opacity(0.65))
                            .frame(maxWidth: .infinity, minHeight: 30)
                            .background(!sessionOnly ? Color.white.opacity(0.18) : .clear, in: Capsule())
                    }
                }
                .padding(2)
                .background(Color.white.opacity(0.08), in: Capsule())
                .padding(.horizontal, 4)
            }

            ScrollView {
                VStack(spacing: 6) {
                    if expanded, sessionOnly, store.agentBrowserChatID != nil {
                        if let g = activeSessionGroup {
                            if g.isRestorable {
                                mobileRestorableGroupRow(g, overlay: overlay)
                            } else {
                                mobileGroupSection(g, tabsByID: tabsByID, expanded: true, overlay: overlay, allowCollapse: false)
                            }
                        } else {
                            Text("No tabs linked to \(sessionTitle) yet. Tap New Tab below to start a group.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.leading)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(10)
                        }
                    } else {
                        // The chat you're in first and open; other chats closed; the rest folded
                        // (BrowserTabListLayout, Shelby 2026-12-08).
                        ForEach(liveGroups) { group in
                            mobileGroupSection(group, tabsByID: tabsByID, expanded: expanded, overlay: overlay, allowCollapse: true)
                        }
                        if liveGroups.isEmpty {
                            ForEach(looseTabs) { tab in
                                mobileTabRow(tab, groupID: nil, expanded: expanded, overlay: overlay)
                            }
                        }
                        mobileFold(otherTabs: liveGroups.isEmpty ? [] : looseTabs, savedGroups: restorableGroups,
                                   expanded: expanded, overlay: overlay)
                    }
                }
            }

            HStack(spacing: 4) {
                Button {
                    openNewBrowserTab()
                    if overlay { tabsExpanded = false }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "plus").frame(width: 28)
                        if expanded { Text("New Tab").font(.subheadline); Spacer() }
                    }
                    .frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
                }
                .accessibilityLabel("New Tab")
                .accessibilityIdentifier("browser-tab-new")

                if expanded {
                    Menu {
                        if let sid = store.agentBrowserChatID, activeSessionGroup == nil {
                            Button {
                                sendAction(.init(kind: "createGroup", tabID: activeTabID, sessionID: sid.uuidString, name: sessionTitle))
                            } label: {
                                Label("Group for \"\(sessionTitle)\"", systemImage: "link.badge.plus")
                            }
                        }
                        Button {
                            creatingGroupForTab = activeTabID.flatMap { tabsByID[$0] }
                            newGroupName = ""
                            showingNewGroupAlert = true
                        } label: {
                            Label("New Tab Group…", systemImage: "rectangle.stack.badge.plus")
                        }
                    } label: {
                        Image(systemName: "rectangle.stack.badge.plus")
                            .font(.subheadline)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("New Tab Group")
                    .accessibilityIdentifier("browser-group-new")
                }
            }
        }
        .foregroundStyle(.white)
        .tint(.white)
        .buttonStyle(.plain)
        .padding(.leading, 6 + leadingInset)
        .padding(.trailing, 6)
        .background(Color(uiColor: .secondarySystemBackground))
        .disabled(!isRunning)
    }

    @ViewBuilder
    private func mobileGroupSection(
        _ group: Companion.BrowserTabGroup,
        tabsByID: [String: Companion.BrowserTab],
        expanded: Bool,
        overlay: Bool,
        allowCollapse: Bool
    ) -> some View {
        let groupTabs = group.tabIDs.compactMap { tabsByID[$0] }
        let title = displayName(for: group)
        let isThisChat = BrowserTabListLayout.isActiveChat(group, activeSessionID: store.agentBrowserChatID)
        let open = !allowCollapse || BrowserTabListLayout.isOpen(group, activeSessionID: store.agentBrowserChatID,
                                                                 selectedTabID: activeTabID, choice: groupOpenChoice[group.id])
        VStack(alignment: .leading, spacing: 3) {
            if expanded {
                HStack(spacing: 6) {
                    Button {
                        if allowCollapse {
                            withAnimation(.easeOut(duration: 0.15)) { groupOpenChoice[group.id] = !open }
                        }
                    } label: {
                        HStack(spacing: 6) {
                            if allowCollapse {
                                Image(systemName: open ? "chevron.down" : "chevron.right")
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundStyle(.white.opacity(0.45))
                                    .frame(width: 12)
                            }
                            Image(systemName: group.sessionID != nil ? "bubble.left" : "square.stack")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.white.opacity(0.6))
                            Text(title)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                            if isThisChat {
                                Text("This chat")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.white.opacity(0.7))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1)
                                    .background(Color.white.opacity(0.12), in: Capsule())
                                    .fixedSize()
                            }
                            Spacer(minLength: 4)
                            Text("\(groupTabs.count)")
                                .font(.caption2.weight(.medium).monospacedDigit())
                                .foregroundStyle(.white.opacity(0.5))
                        }
                        .padding(.horizontal, 8)
                        .frame(minHeight: 34)
                        .contentShape(Rectangle())
                    }
                    .accessibilityIdentifier("browser-group-" + group.id)
                    .accessibilityValue(open ? "Open" : "Closed")
                    .contextMenu { mobileGroupContextMenu(group, title: title) }

                    Button {
                        openNewBrowserTab(inGroup: group.id)
                        if overlay { tabsExpanded = false }
                    } label: {
                        Image(systemName: "plus")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.6))
                            .frame(width: 30, height: 34)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("New tab in \(title)")
                }
            }

            if open {
                ForEach(groupTabs) { tab in
                    mobileTabRow(tab, groupID: group.id, expanded: expanded, overlay: overlay)
                        .padding(.leading, expanded ? 8 : 0)
                }
            }
        }
    }

    /// Tabs no chat uses and saved groups, folded into one row that opens by itself only while it
    /// holds the tab that's showing. The narrow rail shows just its tabs, and only while open.
    @ViewBuilder
    private func mobileFold(otherTabs: [Companion.BrowserTab], savedGroups: [Companion.BrowserTabGroup],
                            expanded: Bool, overlay: Bool) -> some View {
        let open = BrowserTabListLayout.isFoldOpen(otherTabIDs: otherTabs.map(\.id), selectedTabID: activeTabID, choice: foldChoice)
        if !expanded {
            if open {
                ForEach(otherTabs) { tab in
                    mobileTabRow(tab, groupID: nil, expanded: false, overlay: overlay)
                }
            }
        } else if let title = BrowserTabListLayout.foldTitle(otherTabs: otherTabs.count, savedGroups: savedGroups.count) {
            VStack(alignment: .leading, spacing: 3) {
                Button {
                    withAnimation(.easeOut(duration: 0.15)) { foldChoice = !open }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: open ? "chevron.down" : "chevron.right")
                            .font(.system(size: 10, weight: .bold))
                            .frame(width: 12)
                        Text(title)
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Text("\(otherTabs.count + savedGroups.count)")
                            .font(.caption2.weight(.medium).monospacedDigit())
                    }
                    .foregroundStyle(.white.opacity(0.6))
                    .padding(.horizontal, 8)
                    .frame(minHeight: 34)
                    .contentShape(Rectangle())
                }
                .accessibilityIdentifier("browser-fold")
                .accessibilityValue(open ? "Open" : "Closed")

                if open {
                    ForEach(otherTabs) { tab in
                        mobileTabRow(tab, groupID: nil, expanded: true, overlay: overlay)
                            .padding(.leading, 8)
                    }
                    ForEach(savedGroups) { group in
                        mobileRestorableGroupRow(group, overlay: overlay)
                            .padding(.leading, 8)
                    }
                }
            }
            .padding(.top, 4)
        }
    }

    private func mobileRestorableGroupRow(_ group: Companion.BrowserTabGroup, overlay: Bool) -> some View {
        let title = displayName(for: group)
        return Button {
            canvas.frameImage = nil
            frameSeq = 0
            sendAction(.init(kind: "restoreGroup", groupID: group.id))
            if overlay { tabsExpanded = false }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "arrow.counterclockwise")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.6))
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.caption.weight(.semibold)).foregroundStyle(.white).lineLimit(1)
                    Text("Restore \(group.savedTabs.count) saved tab\(group.savedTabs.count == 1 ? "" : "s")")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .contextMenu { mobileGroupContextMenu(group, title: title) }
    }

    private func mobileTabRow(
        _ tab: Companion.BrowserTab,
        groupID: String?,
        expanded: Bool,
        overlay: Bool
    ) -> some View {
        let active = tab.id == activeTabID
        return HStack(spacing: 0) {
            Button {
                selectBrowserTab(tab)
                if overlay { tabsExpanded = false }
            } label: {
                HStack(spacing: 8) {
                    Text(String(tab.displayTitle.prefix(1)).uppercased())
                        .font(.system(size: 14, weight: .semibold))
                        .frame(width: 32, height: 36)
                    if expanded {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(tab.displayTitle).font(.subheadline).lineLimit(1)
                            Text(URL(string: tab.url)?.host ?? tab.url)
                                .font(.caption2).foregroundStyle(active ? AnyShapeStyle(Color.white.opacity(0.75)) : AnyShapeStyle(.secondary)).lineLimit(1)
                        }
                        Spacer(minLength: 0)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .accessibilityLabel(tab.displayTitle)
            .accessibilityValue(active ? "Selected" : "")
            .accessibilityIdentifier("browser-tab-" + tab.id)
            .contextMenu {
                Text(tab.displayTitle)
                if let sid = store.agentBrowserChatID,
                   !(activeSessionGroup?.tabIDs.contains(tab.id) ?? false) {
                    Button {
                        sendAction(.init(kind: "assignTabToGroup", tabID: tab.id, sessionID: sid.uuidString, name: sessionTitle))
                    } label: {
                        Label("Add to \"\(sessionTitle)\"", systemImage: "link")
                    }
                }
                Menu("Move to Group") {
                    ForEach(browserGroups) { g in
                        if g.id != groupID {
                            Button(displayName(for: g)) {
                                sendAction(.init(kind: "assignTabToGroup", tabID: tab.id, groupID: g.id))
                            }
                        }
                    }
                    if !browserGroups.isEmpty { Divider() }
                    Button("New Group…") {
                        creatingGroupForTab = tab
                        newGroupName = ""
                        showingNewGroupAlert = true
                    }
                }
                if groupID != nil {
                    Button("Remove from Group") {
                        sendAction(.init(kind: "assignTabToGroup", tabID: tab.id, groupID: nil))
                    }
                }
                Divider()
                Button("Close Tab", role: .destructive) { closeBrowserTab(tab.id) }
            }
            if expanded {
                Button { closeBrowserTab(tab.id) } label: {
                    Image(systemName: "xmark").font(.caption).frame(width: 36, height: 44)
                }
                .accessibilityLabel("Close " + tab.displayTitle)
                .accessibilityIdentifier("browser-tab-close-" + tab.id)
            }
        }
        .foregroundStyle(active ? .white : .white.opacity(0.75))
        // The tab that's showing in solid blue, so it can't be missed (Shelby, 2026-12-08).
        .background(active ? Color(uiColor: .systemBlue) : .clear, in: RoundedRectangle(cornerRadius: 8))
    }

    @ViewBuilder
    private func mobileGroupContextMenu(_ group: Companion.BrowserTabGroup, title: String) -> some View {
        if group.isRestorable {
            Button {
                sendAction(.init(kind: "restoreGroup", groupID: group.id))
            } label: {
                Label("Restore \(group.savedTabs.count) Saved Tabs", systemImage: "arrow.counterclockwise")
            }
        } else {
            Button {
                openNewBrowserTab(inGroup: group.id)
            } label: {
                Label("New Tab in Group", systemImage: "plus")
            }
        }
        Button {
            renamingGroup = group
            groupNameDraft = title
        } label: {
            Label("Rename Group…", systemImage: "pencil")
        }
        if let sid = store.agentBrowserChatID {
            let linkedHere = group.sessionID?.lowercased() == sid.uuidString.lowercased()
            if linkedHere {
                Button {
                    sendAction(.init(kind: "linkGroupToSession", groupID: group.id, sessionID: nil))
                } label: {
                    Label("Unlink from Session", systemImage: "link.badge.minus")
                }
            } else {
                Button {
                    sendAction(.init(kind: "linkGroupToSession", groupID: group.id, sessionID: sid.uuidString, name: sessionTitle))
                } label: {
                    Label("Link to \"\(sessionTitle)\"", systemImage: "link")
                }
            }
        } else if group.sessionID != nil {
            Button {
                sendAction(.init(kind: "linkGroupToSession", groupID: group.id, sessionID: nil))
            } label: {
                Label("Unlink from Session", systemImage: "link.badge.minus")
            }
        }
        Divider()
        if !group.tabIDs.isEmpty {
            Button("Ungroup Tabs") {
                sendAction(.init(kind: "ungroup", groupID: group.id))
            }
        }
        Button(group.isRestorable ? "Remove Saved Group" : "Close Group", role: .destructive) {
            sendAction(.init(kind: "closeGroup", groupID: group.id))
        }
    }

    private func selectBrowserTab(_ tab: Companion.BrowserTab) {
        pendingTabID = tab.id
        if !tab.url.isEmpty { urlDraft = tab.url }
        canvas.frameImage = nil
        frameSeq = 0
        Task {
            do {
                let resp = try await store.browserAction(.init(kind: "selectTab", tabID: tab.id))
                if let next = resp.status, next != status { status = next }
                if pendingTabID == tab.id { pendingTabID = nil }
                frameSeq = 0
            } catch {
                if pendingTabID == tab.id { pendingTabID = nil }
                showToast(error.localizedDescription)
            }
        }
    }

    private func openNewBrowserTab(inGroup explicitGroupID: String? = nil) {
        pendingTabID = "__new__"
        canvas.frameImage = nil
        frameSeq = 0
        let targetGroupID: String? = {
            if let explicitGroupID { return explicitGroupID }
            if sessionOnly, let g = activeSessionGroup { return g.id }
            if let active = activeTabID, let g = browserGroups.first(where: { $0.tabIDs.contains(active) }) { return g.id }
            return nil
        }()
        let targetSessionID: String? = (explicitGroupID == nil && sessionOnly && targetGroupID == nil)
            ? store.agentBrowserChatID?.uuidString
            : nil
        Task {
            do {
                let resp = try await store.browserAction(.init(
                    kind: "newTab",
                    url: "about:blank",
                    groupID: targetGroupID,
                    sessionID: targetSessionID,
                    name: targetSessionID != nil ? sessionTitle : nil
                ))
                if let next = resp.status, next != status { status = next }
                if pendingTabID == "__new__" { pendingTabID = nil }
                frameSeq = 0
            } catch {
                if pendingTabID == "__new__" { pendingTabID = nil }
                showToast(error.localizedDescription)
            }
        }
    }

    private func closeBrowserTab(_ id: String) {
        if id == activeTabID { canvas.frameImage = nil; frameSeq = 0 }
        sendAction(.init(kind: "closeTab", tabID: id))
    }

    // MARK: - Deck Keyboard & Trackpad Dispatch

    private func handleDeckKey(_ event: DeckKeyEvent) {
        guard isRunning else { return }
        let mods = event.modifiers
        let cmd = (mods & 4) != 0
        let shift = (mods & 8) != 0
        let ctrl = (mods & 2) != 0
        let alt = (mods & 1) != 0

        if cmd && !ctrl && !alt {
            switch event.key.lowercased() {
            case "v":
                pasteToPage()
                return
            case "c":
                copyFromPage()
                return
            case "a":
                sendAction(.init(kind: "selectAll", tabID: activeTabID))
                return
            case "z":
                let command = shift ? "redo" : "undo"
                sendAction(.init(kind: "key", tabID: activeTabID, key: "z", code: "KeyZ", vk: 90, modifiers: mods, commands: [command]))
                return
            case "x":
                sendAction(.init(kind: "key", tabID: activeTabID, key: "x", code: "KeyX", vk: 88, modifiers: mods, commands: ["cut"]))
                return
            case "r":
                sendAction(.init(kind: "reload", tabID: activeTabID))
                return
            case "l":
                urlFocused = true
                return
            case "t":
                frameSeq = 0
                sendAction(.init(kind: "newTab", url: "about:blank"))
                return
            case "[":
                sendAction(.init(kind: "back", tabID: activeTabID))
                return
            case "]":
                sendAction(.init(kind: "forward", tabID: activeTabID))
                return
            default:
                break
            }
        }

        if !cmd && !ctrl && !alt && event.vk == 0, let text = event.text, !text.isEmpty {
            sendAction(.init(kind: "insertText", tabID: activeTabID, text: text))
            return
        }

        sendAction(.init(
            kind: "key",
            tabID: activeTabID,
            text: (!cmd && !ctrl && !alt) ? event.text : nil,
            key: event.key,
            code: event.code,
            vk: event.vk,
            modifiers: mods
        ))
    }

    private func handleTrackpadMove(_ delta: CGSize) {
        guard isRunning else { return }
        if !trackpadHintDismissed { trackpadHintDismissed = true }
        if !canvas.cursorVisible {
            canvas.cursorVisible = true
            if canvas.cursorCDP == .zero {
                canvas.cursorCDP = CGPoint(x: viewportSize.width / 2, y: viewportSize.height / 2)
            }
        }
        // Subtle velocity-based pointer acceleration so slow moves are pixel-precise and fast flicks cross the page.
        let speed = hypot(delta.width, delta.height)
        let gain: CGFloat = speed < 3 ? 1.55 : min(3.2, 1.55 + (speed - 3) * 0.08)
        let nx = min(max(0, canvas.cursorCDP.x + delta.width * gain), viewportSize.width)
        let ny = min(max(0, canvas.cursorCDP.y + delta.height * gain), viewportSize.height)
        canvas.cursorCDP = CGPoint(x: nx, y: ny)

        let now = Date()
        if now.timeIntervalSince(gestureScratch.lastMoveSend) >= 0.035 {
            gestureScratch.lastMoveSend = now
            sendAction(.init(
                kind: "move",
                tabID: activeTabID,
                x: Double(nx),
                y: Double(ny),
                button: leftMouseHeld ? "left" : "none"
            ))
        }
    }

    private func handleTrackpadTap(clickCount: Int) {
        guard isRunning else { return }
        // The finger's wobble moved the pointer a little; the click is for what it was on.
        if let aimed = gestureScratch.pointerAtTouch { canvas.cursorCDP = aimed }
        if !trackpadHintDismissed { trackpadHintDismissed = true }
        canvas.cursorVisible = true
        pulseCursor()
        sendAction(.init(
            kind: "tap",
            tabID: activeTabID,
            x: Double(canvas.cursorCDP.x),
            y: Double(canvas.cursorCDP.y),
            clickCount: clickCount
        ))
    }

    private func handleTrackpadRightClick() {
        guard isRunning else { return }
        if !trackpadHintDismissed { trackpadHintDismissed = true }
        canvas.cursorVisible = true
        pulseCursor()
        sendAction(.init(
            kind: "rightClick",
            tabID: activeTabID,
            x: Double(canvas.cursorCDP.x),
            y: Double(canvas.cursorCDP.y)
        ))
    }

    private func handleTrackpadLeftButton(down: Bool) {
        guard isRunning else { return }
        if !trackpadHintDismissed { trackpadHintDismissed = true }
        canvas.cursorVisible = true
        leftMouseHeld = down
        if down { pulseCursor() }
        sendAction(.init(
            kind: down ? "mouseDown" : "mouseUp",
            tabID: activeTabID,
            x: Double(canvas.cursorCDP.x),
            y: Double(canvas.cursorCDP.y),
            clickCount: 1,
            button: "left"
        ))
    }

    private func handleTrackpadScroll(_ delta: CGSize) {
        guard isRunning else { return }
        if !trackpadHintDismissed { trackpadHintDismissed = true }
        canvas.cursorVisible = true
        gestureScratch.trackpadScrollAccum.width += delta.width
        gestureScratch.trackpadScrollAccum.height += delta.height
        let now = Date()
        if now.timeIntervalSince(gestureScratch.lastTrackpadScrollSend) >= 0.05 {
            let sendDX = -Double(gestureScratch.trackpadScrollAccum.width * 2.2)
            let sendDY = -Double(gestureScratch.trackpadScrollAccum.height * 2.2)
            gestureScratch.trackpadScrollAccum = .zero
            gestureScratch.lastTrackpadScrollSend = now
            sendAction(.init(
                kind: "scroll",
                tabID: activeTabID,
                x: Double(canvas.cursorCDP.x),
                y: Double(canvas.cursorCDP.y),
                deltaX: sendDX,
                deltaY: sendDY
            ))
        }
    }

    private func pulseCursor() {
        canvas.cursorClicking = true
        Task {
            try? await Task.sleep(for: .milliseconds(160))
            canvas.cursorClicking = false
        }
    }

    private func pasteToPage() {
        if let clip = UIPasteboard.general.string, !clip.isEmpty {
            sendAction(.init(kind: "insertText", tabID: activeTabID, text: clip))
            showToast("Pasted to page")
        } else {
            showToast("Clipboard is empty")
        }
    }

    private func copyFromPage() {
        Task {
            if let resp = try? await store.browserAction(.init(kind: "copy", tabID: activeTabID)),
               let copied = resp.text, !copied.isEmpty {
                UIPasteboard.general.string = copied
                showToast("Copied selection")
            } else {
                showToast("Nothing selected")
            }
        }
    }

    // MARK: - Touch Coordinate Mapping

    private func aspectFitRect(imageSize: CGSize, in container: CGSize, alignTop: Bool = false) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0, container.width > 0, container.height > 0 else {
            return CGRect(origin: .zero, size: container)
        }
        let scale = min(container.width / imageSize.width, container.height / imageSize.height)
        let w = imageSize.width * scale
        let h = imageSize.height * scale
        let y = alignTop ? 0 : (container.height - h) / 2
        return CGRect(x: (container.width - w) / 2, y: y, width: w, height: h)
    }

    private func screenPoint(from cdp: CGPoint, fitted: CGRect) -> CGPoint {
        let nx = cdp.x / max(1, viewportSize.width)
        let ny = cdp.y / max(1, viewportSize.height)
        let baseX = fitted.minX + nx * fitted.width
        let baseY = fitted.minY + ny * fitted.height
        let cx = fitted.midX
        let cy = fitted.midY
        return CGPoint(
            x: (baseX - cx) * zoomScale + cx + panOffset.width,
            y: (baseY - cy) * zoomScale + cy + panOffset.height
        )
    }

    private func cdpPoint(from location: CGPoint, fitted: CGRect) -> CGPoint? {
        guard fitted.width > 0, fitted.height > 0 else { return nil }
        let cx = fitted.midX
        let cy = fitted.midY
        let unpannedX = (location.x - panOffset.width - cx) / zoomScale + cx
        let unpannedY = (location.y - panOffset.height - cy) / zoomScale + cy
        let nx = (unpannedX - fitted.minX) / fitted.width
        let ny = (unpannedY - fitted.minY) / fitted.height
        guard nx >= 0, nx <= 1, ny >= 0, ny <= 1 else { return nil }
        return CGPoint(x: nx * viewportSize.width, y: ny * viewportSize.height)
    }

    /// A finger on the page: a tap until it has slid past `tapSlop`, then a scroll (or a pan when
    /// zoomed in) from where it landed. There's nothing in between, so no touch is lost: a thumb
    /// rolls 10-14 pt on an ordinary tap.
    private static let tapSlop: CGFloat = 14

    /// Typing hides part of the page behind the keyboard: start at the field, the last place tapped.
    private func showWhereTyping() {
        canvas.shift = nil
        canvas.focusY = canvas.lastTap.map {
            screenPoint(from: $0, fitted: aspectFitRect(imageSize: viewportSize, in: viewportContainerSize)).y
        }
    }

    /// The finger moved this far. While typing, it first uncovers the rest of the page, then scrolls it.
    private func slide(by moved: CGSize, place: BrowserPagePlace) {
        var moved = moved
        if place.hidden > 0 {
            let from = canvas.shift ?? place.shift
            let to = min(place.hidden, max(0, from - moved.height))
            canvas.shift = to
            moved.height += to - from
        }
        gestureScratch.scrollAccumulator.width += moved.width
        gestureScratch.scrollAccumulator.height += moved.height
    }

    private func handleDragChanged(_ value: DragGesture.Value, place: BrowserPagePlace) {
        gestureScratch.begin(at: value.startLocation)
        guard !gestureScratch.pinched else { return }
        let distance = hypot(value.translation.width, value.translation.height)
        if distance > Self.tapSlop { gestureScratch.sliding = true }
        guard gestureScratch.sliding else { return }
        if zoomScale > 1.05 {
            panOffset = CGSize(width: basePanOffset.width + value.translation.width,
                               height: basePanOffset.height + value.translation.height)
            return
        }
        let prev = gestureScratch.lastDragLocation ?? value.startLocation
        gestureScratch.lastDragLocation = value.location
        slide(by: CGSize(width: value.location.x - prev.x, height: value.location.y - prev.y), place: place)
        if Date().timeIntervalSince(gestureScratch.lastScrollSend) >= 0.08 { sendScroll(at: value.location, fitted: place.fitted) }
    }

    private func sendScroll(at location: CGPoint, fitted: CGRect) {
        let moved = gestureScratch.scrollAccumulator
        guard hypot(moved.width, moved.height) >= 0.5, let pt = cdpPoint(from: location, fitted: fitted) else { return }
        gestureScratch.scrollAccumulator = .zero
        gestureScratch.lastScrollSend = Date()
        sendAction(.init(kind: "scroll", tabID: activeTabID, x: Double(pt.x), y: Double(pt.y),
                         deltaX: -Double(moved.width * viewportSize.width / max(1, fitted.width)),
                         deltaY: -Double(moved.height * viewportSize.height / max(1, fitted.height))))
    }

    private func handleDragEnded(_ value: DragGesture.Value, place: BrowserPagePlace) {
        let fitted = place.fitted
        gestureScratch.begin(at: value.startLocation)
        defer { gestureScratch.end() }
        guard !gestureScratch.pinched else { return }
        if gestureScratch.sliding || hypot(value.translation.width, value.translation.height) > Self.tapSlop {
            if zoomScale > 1.05 {
                basePanOffset = panOffset
            } else {
                // The last bit of the scroll, and all of a quick short one.
                let prev = gestureScratch.lastDragLocation ?? value.startLocation
                slide(by: CGSize(width: value.location.x - prev.x, height: value.location.y - prev.y), place: place)
                sendScroll(at: value.location, fitted: fitted)
            }
            return
        }
        // Where the finger landed is what it aimed at.
        guard let pt = cdpPoint(from: value.startLocation, fitted: fitted) else { return }
        urlFocused = false
        canvas.cursorCDP = pt
        canvas.lastTap = pt
        canvas.tapRipple = value.startLocation
        Task {
            try? await Task.sleep(for: .milliseconds(260))
            canvas.tapRipple = nil
        }
        sendAction(.init(kind: "tap", tabID: activeTabID, x: Double(pt.x), y: Double(pt.y), clickCount: 1))
    }

    // MARK: - Networking & Loops

    private func runSessionLoop() async {
        await showFirstTab()
        if isRunning { scheduleViewportSync(immediate: true) }
        await withTaskGroup(of: Void.self) { group in
            // Frame long-poll stream
            group.addTask { @MainActor in
                while !Task.isCancelled {
                    guard self.isRunning else {
                        try? await Task.sleep(for: .milliseconds(500))
                        continue
                    }
                    do {
                        if pendingTabID != nil {
                            try? await Task.sleep(for: .milliseconds(80))
                            continue
                        }
                        let requestedTab = activeTabID
                        let result = try await store.browserFrame(after: frameSeq, tab: requestedTab)
                        guard pendingTabID == nil, requestedTab == activeTabID else { continue }
                        if let returnedTab = result.tabID, let current = activeTabID, returnedTab != current {
                            continue
                        }
                        if let img = result.image { canvas.frameImage = img }
                        frameSeq = result.seq
                        if result.viewportWidth > 0, result.viewportHeight > 0 {
                            let nextSize = CGSize(width: result.viewportWidth, height: result.viewportHeight)
                            if viewportSize != nextSize { viewportSize = nextSize }
                        }
                        if errorMessage != nil { errorMessage = nil }
                    } catch is CancellationError {
                        break
                    } catch {
                        try? await Task.sleep(for: .milliseconds(700))
                    }
                }
            }
            // Periodic tab / URL / status sync
            group.addTask { @MainActor in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(3))
                    guard !Task.isCancelled else { break }
                    await loadStatus()
                }
            }
        }
    }

    private func loadStatus(preferredChat: UUID? = nil) async {
        do {
            let next = try await store.browserStatus(chat: preferredChat)
            if let pending = pendingTabID, next.selectedTabID != pending {
                return
            }
            if next != status { status = next }
            if errorMessage != nil { errorMessage = nil }
            if !next.isRunning {
                canvas.frameImage = nil
                frameSeq = 0
            } else if next.viewportWidth > 0, next.viewportHeight > 0 {
                let nextSize = CGSize(width: next.viewportWidth, height: next.viewportHeight)
                if viewportSize != nextSize { viewportSize = nextSize }
            }
        } catch is CancellationError {
            return
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Opens what a link asks for (BrowserLink): its tab as it was left, or its page in a tab of its own.
    private func follow(_ link: BrowserLink) async {
        linkNumber += 1
        let number = linkNumber
        viewportSyncTask?.cancel()
        followingLink = true
        pendingTabID = "__new__"
        canvas.frameImage = nil
        frameSeq = 0
        if let url = link.url { urlDraft = url }
        defer {
            if number == linkNumber {
                followingLink = false
                starting = false
                if pendingTabID == "__new__" { pendingTabID = nil }
                frameSeq = 0
                lastSentViewport = nil
                scheduleViewportSync(immediate: true)
            }
        }
        do {
            // Without the chat: asking with it would switch to (and reopen) its usual tab.
            var now = try await store.browserStatus()
            if !now.isRunning {
                starting = true
                now = try await store.browserStart()
                starting = false
            }
            let chat = store.agentBrowserChatID
            var canRestore = true
            for _ in 0..<3 {
                guard number == linkNumber else { return }
                let pages = now.tabs.map { BrowserLink.Page(id: $0.id, url: $0.url) }
                switch link.step(tabs: pages, groups: now.groups ?? [], chat: chat?.uuidString, canRestore: canRestore) {
                case .select(let id, let byAddress):
                    // Let go of the tab that was showing first: with its phone size still set, the
                    // service would reload this one to fit, and lose what's typed in it.
                    await store.browserDetach()
                    let reply = try await store.browserAction(.init(kind: "selectTab", tabID: id, url: byAddress ? link.url : nil))
                    guard number == linkNumber else { return }
                    if let next = reply.status { now = next }
                    guard now.selectedTabID == id else { continue }   // Closed just now.
                    finish(now, keepsPage: true)
                    return
                case .restore(let group, let showing):
                    canRestore = false
                    let saved = now.groups?.first { $0.id == group }?.savedTabs.count
                    if let next = try await store.browserAction(.init(kind: "restoreGroup", groupID: group)).status { now = next }
                    guard let showing, let tabs = now.groups?.first(where: { $0.id == group })?.tabIDs,
                          tabs.count == saved, tabs.indices.contains(showing) else { continue }
                    if let next = try await store.browserAction(.init(kind: "selectTab", tabID: tabs[showing])).status { now = next }
                    guard number == linkNumber else { return }
                    finish(now, keepsPage: false)
                    return
                case .open(let url, let home, let empty):
                    var group: String?, session: String?
                    switch home {
                    case .group(let id): group = id
                    case .newGroup(let chat): session = chat
                    case .ungrouped: break
                    }
                    let name = session == nil ? nil : sessionTitle
                    let before = Set(pages.map(\.id))
                    if let empty {
                        _ = try await store.browserAction(.init(kind: "navigate", tabID: empty, url: url))
                        if group != nil || session != nil {
                            _ = try await store.browserAction(.init(kind: "assignTabToGroup", tabID: empty, groupID: group, sessionID: session, name: name))
                        }
                        if let next = try await store.browserAction(.init(kind: "selectTab", tabID: empty)).status { now = next }
                    } else if let next = try await store.browserAction(.init(kind: "newTab", url: url, groupID: group, sessionID: session, name: name)).status {
                        now = next
                    }
                    guard number == linkNumber else { return }
                    if empty == nil, now.selectedTabID.map(before.contains) ?? true { showToast("That page couldn’t be opened.", seconds: 4) }
                    finish(now, keepsPage: false)
                    return
                case .usual(let closed):
                    now = try await store.browserStatus(chat: chat)
                    guard number == linkNumber else { return }
                    status = now
                    if closed { showToast("That tab was closed.", seconds: 4) }
                    return
                }
            }
            status = now
            showToast("That tab was closed.", seconds: 4)
        } catch {
            guard number == linkNumber else { return }
            // Left the app before it was done: opened on the way back.
            if Task.isCancelled || error is CancellationError { store.agentBrowserLink = link; return }
            if isRunning { showToast(error.localizedDescription) } else { errorMessage = error.localizedDescription }
        }
    }

    private func finish(_ next: Companion.BrowserStatus, keepsPage keep: Bool) {
        status = next
        store.agentBrowserLinkedTab = next.selectedTabID
        keepsPage = keep
    }

    /// The browser shows (again): what a link asks for, the tab one opened before, or the chat's usual tab.
    private func showFirstTab() async {
        if let link = store.agentBrowserLink {
            store.agentBrowserLink = nil
            await follow(link)
            return
        }
        guard let linked = store.agentBrowserLinkedTab else {
            await loadStatus(preferredChat: store.agentBrowserChatID)
            return
        }
        keepsPage = true
        await loadStatus()
        guard isRunning, status?.tabs.contains(where: { $0.id == linked }) == true else {
            store.agentBrowserLinkedTab = nil
            await loadStatus(preferredChat: store.agentBrowserChatID)
            return
        }
        // Connected before the phone's size is set, or setting it would reload the page.
        if status?.selectedTabID == linked,
           let next = try? await store.browserAction(.init(kind: "selectTab", tabID: linked)).status { status = next }
    }

    private func startBrowser() {
        guard !starting else { return }
        starting = true
        errorMessage = nil
        Task {
            defer { starting = false }
            do {
                let next = try await store.browserStart(chat: store.agentBrowserChatID)
                status = next
                frameSeq = 0
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    /// Typed on iOS's keyboard (BrowserPageTyping).
    private func typeOnPage(_ stroke: PageStroke) {
        guard isRunning else { return }
        switch stroke {
        case let .key(key, code, vk, text, shift):
            enqueue(.init(kind: "key", tabID: activeTabID, text: text, key: key, code: code, vk: vk, modifiers: shift ? 8 : 0))
        case let .text(text):
            enqueue(.init(kind: "insertText", tabID: activeTabID, text: text))
        }
    }

    private func sendAction(_ action: Companion.BrowserActionRequest) {
        // A tap, a paste, another tab…: what's typed next starts afresh, after all that was typed before.
        if action.kind != "move", action.kind != "scroll" { pageTyping.reset() }
        enqueue(action)
    }

    private func enqueue(_ action: Companion.BrowserActionRequest) {
        gestureScratch.enqueue(action) { [store] req in
            do {
                let resp = try await store.browserAction(req)
                if let next = resp.status, next != status { status = next }
            } catch {
                showToast(error.localizedDescription)
            }
        }
    }

    private func showToast(_ text: String, seconds: Double = 1.6) {
        toastText = text
        Task {
            try? await Task.sleep(for: .seconds(seconds))
            if toastText == text { toastText = nil }
        }
    }
}

@MainActor
@Observable
private final class BrowserLiveCanvasState {
    var frameImage: UIImage?
    var cursorCDP = CGPoint(x: 720, y: 480)
    var cursorVisible = false
    var cursorClicking = false
    var tapRipple: CGPoint?
    /// The last place tapped, on the page.
    var lastTap: CGPoint?
    /// While typing: the height of the field on the whole page's area, and how far the page has been
    /// moved up by hand (nil: wherever shows the field).
    var focusY: CGFloat?
    var shift: CGFloat?
}

/// Where the page is drawn, and while typing, how much of it is out of sight and how far it's moved up.
private struct BrowserPagePlace {
    var fitted: CGRect
    var hidden: CGFloat
    var shift: CGFloat
}

@MainActor
private final class BrowserGestureScratch {
    var lastMoveSend = Date.distantPast
    var lastTrackpadScrollSend = Date.distantPast
    var trackpadScrollAccum = CGSize.zero
    var scrollAccumulator = CGSize.zero
    var lastScrollSend = Date.distantPast
    var lastDragLocation: CGPoint?
    /// This touch has moved too far to be a tap.
    var sliding = false
    /// A second finger zoomed during this touch, so it's neither a tap nor a scroll.
    var pinched = false
    private var touchStart: CGPoint?
    /// Where the trackpad's pointer was when a finger landed on the pad.
    var pointerAtTouch: CGPoint?

    /// Starts afresh for a new touch, also when the last one was taken away without ending.
    func begin(at start: CGPoint) {
        guard touchStart != start else { return }
        end()
        touchStart = start
    }

    func end() {
        touchStart = nil; lastDragLocation = nil; scrollAccumulator = .zero
        sliding = false; pinched = false
    }

    private var actionTask: Task<Void, Never>?
    private var pendingMove: Companion.BrowserActionRequest?
    private var pendingScroll: Companion.BrowserActionRequest?
    private var queue: [Companion.BrowserActionRequest] = []

    /// Serializes browser actions so keystrokes never arrive out-of-order over Tailscale/relay,
    /// while coalescing high-frequency `move` and `scroll` events into the latest value.
    func enqueue(
        _ action: Companion.BrowserActionRequest,
        perform: @escaping @MainActor (Companion.BrowserActionRequest) async -> Void
    ) {
        if action.kind == "move" {
            pendingMove = action
        } else if action.kind == "scroll" {
            if var existing = pendingScroll, existing.tabID == action.tabID {
                existing.deltaX = (existing.deltaX ?? 0) + (action.deltaX ?? 0)
                existing.deltaY = (existing.deltaY ?? 0) + (action.deltaY ?? 0)
                existing.x = action.x
                existing.y = action.y
                pendingScroll = existing
            } else {
                pendingScroll = action
            }
        } else {
            // Flush any coalesced pointer move before discrete clicks/keys so clicks hit the right spot.
            if let move = pendingMove {
                pendingMove = nil
                queue.append(move)
            }
            queue.append(action)
        }
        guard actionTask == nil else { return }
        actionTask = Task { @MainActor [weak self] in
            defer { self?.actionTask = nil }
            while let self {
                let next: Companion.BrowserActionRequest?
                if !self.queue.isEmpty {
                    next = self.takeNext()
                } else if let scroll = self.pendingScroll {
                    self.pendingScroll = nil
                    next = scroll
                } else if let move = self.pendingMove {
                    self.pendingMove = nil
                    next = move
                } else {
                    next = nil
                }
                guard let req = next else { break }
                await perform(req)
            }
        }
    }

    /// Each key goes by itself, in turn. On a slow connection, letters that piled up behind the last
    /// one catch up in one go, so typing never falls further and further behind.
    private func takeNext() -> Companion.BrowserActionRequest {
        let first = queue.removeFirst()
        guard var text = Self.typed(first) else { return first }
        var joined = 0
        while joined < queue.count, queue[joined].tabID == first.tabID, let more = Self.typed(queue[joined]) {
            text += more; joined += 1
        }
        guard joined >= 3 else { return first }
        queue.removeFirst(joined)
        return .init(kind: "insertText", tabID: first.tabID, text: text)
    }

    private static func typed(_ action: Companion.BrowserActionRequest) -> String? {
        if action.kind == "insertText" { return action.text }
        guard action.kind == "key", let text = action.text, text == action.key, text.count == 1,
              action.commands == nil, [0, 8].contains(action.modifiers ?? 0) else { return nil }
        return text
    }
}

private struct BrowserLiveCanvas: View {
    let canvas: BrowserLiveCanvasState
    let viewportSize: CGSize
    let alignTop: Bool
    /// The page's area without the keyboard, kept while typing so the page isn't laid out again.
    let pageHeight: CGFloat?
    let zoomScale: CGFloat
    let panOffset: CGSize
    let leftMouseHeld: Bool
    let isRunning: Bool
    let onContainerSizeChange: (CGSize) -> Void
    let onRunningChanged: (Bool) -> Void
    let onDragChanged: (DragGesture.Value, BrowserPagePlace) -> Void
    let onDragEnded: (DragGesture.Value, BrowserPagePlace) -> Void
    let onPinchChanged: (CGFloat) -> Void
    let onPinchEnded: () -> Void

    private func aspectFitRect(imageSize: CGSize, in container: CGSize) -> CGRect {
        guard container.width > 0, container.height > 0, imageSize.width > 0, imageSize.height > 0 else {
            return CGRect(origin: .zero, size: container)
        }
        let scale = min(container.width / imageSize.width, container.height / imageSize.height)
        let w = imageSize.width * scale
        let h = imageSize.height * scale
        let y = alignTop ? 0 : (container.height - h) / 2
        return CGRect(x: (container.width - w) / 2, y: y, width: w, height: h)
    }

    private func place(in area: CGSize, visible: CGFloat) -> BrowserPagePlace {
        let hidden = max(0, area.height - visible)
        let wanted = canvas.shift ?? canvas.focusY.map { $0 - visible * 0.45 } ?? 0
        let shift = min(hidden, max(0, wanted))
        let fitted = aspectFitRect(imageSize: canvas.frameImage?.size ?? viewportSize, in: area)
        return BrowserPagePlace(fitted: fitted.offsetBy(dx: 0, dy: -shift), hidden: hidden, shift: shift)
    }

    private func screenPoint(from cdp: CGPoint, fitted: CGRect) -> CGPoint {
        let nx = cdp.x / max(1, viewportSize.width)
        let ny = cdp.y / max(1, viewportSize.height)
        let baseX = fitted.minX + nx * fitted.width
        let baseY = fitted.minY + ny * fitted.height
        let sx = fitted.midX + (baseX - fitted.midX) * zoomScale + panOffset.width
        let sy = fitted.midY + (baseY - fitted.midY) * zoomScale + panOffset.height
        return CGPoint(x: sx, y: sy)
    }

    var body: some View {
        GeometryReader { geo in
            let area = CGSize(width: geo.size.width, height: max(geo.size.height, pageHeight ?? 0))
            let place = place(in: area, visible: geo.size.height)
            let fitted = place.fitted
            ZStack {
                if let image = canvas.frameImage {
                    Image(uiImage: image)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: fitted.width, height: fitted.height)
                        .scaleEffect(zoomScale)
                        .offset(panOffset)
                        .position(x: fitted.midX, y: fitted.midY)
                } else {
                    VStack(spacing: 10) {
                        ProgressView().tint(.white)
                        Text("Connecting to Mac browser…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .position(x: geo.size.width / 2, y: geo.size.height / 2)
                }

                if canvas.cursorVisible, canvas.frameImage != nil {
                    let pt = screenPoint(from: canvas.cursorCDP, fitted: fitted)
                    BrowserPointerView(clicking: canvas.cursorClicking, dragging: leftMouseHeld)
                        .position(x: pt.x, y: pt.y)
                        .allowsHitTesting(false)
                }

                if let ripple = canvas.tapRipple {
                    Circle()
                        .stroke(Color.accentColor, lineWidth: 2)
                        .fill(Color.accentColor.opacity(0.22))
                        .frame(width: 28, height: 28)
                        .position(ripple)
                        .allowsHitTesting(false)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .clipped()
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Web page")
            .accessibilityIdentifier("browser-live-page")
            .onAppear { onContainerSizeChange(area) }
            .onChange(of: area) { _, next in onContainerSizeChange(next) }
            .onChange(of: isRunning) { _, running in onRunningChanged(running) }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in onDragChanged(value, place) }
                    .onEnded { value in onDragEnded(value, place) }
            )
            .simultaneousGesture(
                MagnificationGesture()
                    .onChanged { value in onPinchChanged(value) }
                    .onEnded { _ in onPinchEnded() }
            )
        }
    }
}

// MARK: - Pointer Overlay

/// Crisp macOS-style arrow pointer drawn over the live browser viewport, with its hotspot at (0, 0).
private struct BrowserPointerView: View {
    let clicking: Bool
    let dragging: Bool

    var body: some View {
        ZStack(alignment: .topLeading) {
            if clicking || dragging {
                Circle()
                    .stroke(Color.accentColor, lineWidth: 2)
                    .fill(Color.accentColor.opacity(dragging ? 0.25 : 0.15))
                    .frame(width: 24, height: 24)
                    .offset(x: -12, y: -12)
            }
            PointerArrowShape()
                .fill(Color.black)
                .overlay(PointerArrowShape().stroke(Color.white, lineWidth: 1.5))
                .frame(width: 16, height: 21)
                .shadow(color: .black.opacity(0.45), radius: 2, x: 0, y: 1)
        }
        .frame(width: 1, height: 1, alignment: .topLeading)
    }
}

private struct PointerArrowShape: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: 0, y: 0))
        p.addLine(to: CGPoint(x: 0, y: rect.height * 0.86))
        p.addLine(to: CGPoint(x: rect.width * 0.28, y: rect.height * 0.65))
        p.addLine(to: CGPoint(x: rect.width * 0.50, y: rect.height))
        p.addLine(to: CGPoint(x: rect.width * 0.68, y: rect.height * 0.91))
        p.addLine(to: CGPoint(x: rect.width * 0.46, y: rect.height * 0.57))
        p.addLine(to: CGPoint(x: rect.width * 0.85, y: rect.height * 0.57))
        p.closeSubpath()
        return p
    }
}

// MARK: - Native-Matched Multi-Touch Duo Keyboard
private extension MobileAgentBrowserView {
    func dismissPendingLogin(_ prompt: Companion.BrowserPendingLogin, neverForSite: Bool) {
        locallyDismissedLoginID = prompt.id
        Task {
            if let resp = try? await store.browserDismissSecret(.init(captureID: prompt.id, neverForSite: neverForSite)),
               let updated = resp.status {
                status = updated
            }
        }
    }
}

/// Compact sheet presented from Mobile Agent Browser to save a captured login directly into the
/// Mac's Keychain (the password stays in `chatterboxd` memory and never travels over the network).
private struct MobileBrowserSaveSecretSheet: View {
    @Environment(MobileStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    let prompt: Companion.BrowserPendingLogin
    let activeChatID: UUID?
    let onSaved: (Companion.BrowserStatus?, String) -> Void
    let onDismissPrompt: (Bool) -> Void

    @State private var name = ""
    @State private var variable = ""
    @State private var variableEdited = false
    @State private var username = ""
    @State private var note = ""
    @State private var everywhere = true
    @State private var selectedProjects: Set<String> = []
    @State private var selectedStudios: Set<UUID> = []
    @State private var projects: [Companion.SecretsResponse.ProjectOption] = []
    @State private var studios: [Companion.SecretsResponse.StudioOption] = []
    @State private var saveSite = true
    @State private var saveAsNew = false
    @State private var saving = false
    @State private var problem: String?

    private var updatingExisting: Bool { prompt.isUpdate && !saveAsNew }

    private static func variableName(from text: String) -> String {
        let cleaned = text.uppercased()
            .replacingOccurrences(of: "[^A-Z0-9]+", with: "_", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        return cleaned.first?.isLetter == true ? cleaned : (cleaned.isEmpty ? "" : "SECRET_" + cleaned)
    }

    private static func isValidVariable(_ text: String) -> Bool {
        text.range(of: "^[A-Z][A-Z0-9_]*$", options: .regularExpression) != nil
    }

    private var canSave: Bool {
        !saving
            && !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && Self.isValidVariable(variable.trimmingCharacters(in: .whitespacesAndNewlines).uppercased())
            && (everywhere || !selectedProjects.isEmpty || !selectedStudios.isEmpty)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name", text: $name)
                        .onChange(of: name) { _, next in
                            if !variableEdited && !updatingExisting {
                                variable = Self.variableName(from: next)
                            }
                        }
                    TextField("Username or email", text: $username)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("Variable", text: Binding(
                        get: { variable },
                        set: { variable = $0.uppercased(); variableEdited = true }
                    ))
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled()
                    .font(.body.monospaced())
                    TextField("Note", text: $note, axis: .vertical)
                        .lineLimit(1...3)
                } header: {
                    Text(prompt.host)
                } footer: {
                    let v = variable.isEmpty ? "NAME" : variable
                    Text("Saved straight to your Mac's Keychain without sending the password over the network. Agents get $\(v) and $\(v)_USER.")
                }

                Section {
                    Toggle("Link site for Agent Browser auto-login", isOn: $saveSite)
                    if prompt.isUpdate {
                        Button(saveAsNew
                               ? "Update existing “\(prompt.existingSecretName ?? prompt.suggestedName)” instead"
                               : "Save as a separate secret instead") {
                            saveAsNew.toggle()
                            if saveAsNew {
                                variableEdited = false
                                variable = Self.variableName(from: name)
                            } else if let v = prompt.existingSecretVariable {
                                variable = v
                                variableEdited = true
                            }
                        }
                    }
                }

                Section("Available to") {
                    Toggle("All sessions", isOn: $everywhere)
                    if !everywhere {
                        ForEach(studios) { studio in
                            Toggle("\(studio.name) Studio", isOn: Binding(
                                get: { selectedStudios.contains(studio.id) },
                                set: { on in
                                    if on { selectedStudios.insert(studio.id) } else { selectedStudios.remove(studio.id) }
                                }
                            ))
                        }
                        ForEach(projects) { project in
                            Toggle(project.name, isOn: Binding(
                                get: { selectedProjects.contains(project.folder) },
                                set: { on in
                                    if on { selectedProjects.insert(project.folder) } else { selectedProjects.remove(project.folder) }
                                }
                            ))
                        }
                    }
                }

                if let problem {
                    Section {
                        Text(problem)
                            .font(.footnote)
                            .foregroundStyle(.orange)
                    }
                }

                Section {
                    Button("Never ask for \(prompt.host)", role: .destructive) {
                        onDismissPrompt(true)
                        dismiss()
                    }
                }
            }
            .navigationTitle(updatingExisting ? "Update Secret" : "Save to Secrets")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(updatingExisting ? "Update" : "Save") { submit() }
                        .disabled(!canSave)
                }
            }
        }
        .presentationDetents([.medium, .large])
        .task {
            name = prompt.suggestedName
            variable = prompt.suggestedVariable
            variableEdited = prompt.isUpdate
            username = prompt.username
            note = prompt.suggestedNote
            if let resp = try? await store.secrets() {
                projects = resp.projects
                studios = resp.studios
                if let existingID = prompt.existingSecretID,
                   let existing = resp.secrets.first(where: { $0.id == existingID }) {
                    everywhere = existing.projects.isEmpty && existing.studios.isEmpty
                    selectedProjects = Set(existing.projects)
                    selectedStudios = Set(existing.studios)
                } else if let chatID = activeChatID,
                          let group = store.chatList?.groups.first(where: { $0.chats.contains(where: { $0.id == chatID }) }),
                          let chat = group.chats.first(where: { $0.id == chatID }) {
                    if let studioID = group.studioID, studios.contains(where: { $0.id == studioID }) {
                        everywhere = false
                        selectedStudios = [studioID]
                    } else if let projectName = chat.project,
                              let match = projects.first(where: { $0.name.caseInsensitiveCompare(projectName) == .orderedSame }) {
                        everywhere = false
                        selectedProjects = [match.folder]
                    }
                }
            }
        }
    }

    private func submit() {
        saving = true
        problem = nil
        let req = Companion.BrowserSaveSecretRequest(
            captureID: prompt.id,
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            variable: variable.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
            username: username.trimmingCharacters(in: .whitespacesAndNewlines),
            note: note.trimmingCharacters(in: .whitespacesAndNewlines),
            projects: everywhere ? [] : Array(selectedProjects),
            studios: everywhere ? [] : Array(selectedStudios),
            updateSecretID: updatingExisting ? prompt.existingSecretID : nil,
            saveSite: saveSite
        )
        Task {
            do {
                let resp = try await store.browserSaveSecret(req)
                onSaved(resp.status, resp.text ?? "Saved to Chatterbox Secrets")
                dismiss()
            } catch {
                problem = error.localizedDescription
                saving = false
            }
        }
    }
}

/// Agent Browser over the open session's pane, leaving the list and the rail. It watches the
/// browser's state itself, so opening it never re-evaluates the list or the session under it.
struct BrowserBesidePane: ViewModifier {
    let hosts: MobileHosts?
    /// The tab on screen: the browser shows in one tab at a time.
    let isSelected: Bool

    func body(content: Content) -> some View {
        let target = isSelected ? hosts?.browserBesidePresentation : nil
        content
            .accessibilityHidden(target != nil)
            .overlay {
                if let target {
                    MobileAgentBrowserView(beside: true)
                        .id(target.id)
                        .environment(target.store)
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("browser-beside")
                        // The session's message box may still have the keyboard.
                        .onAppear { UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil) }
                }
            }
    }
}
