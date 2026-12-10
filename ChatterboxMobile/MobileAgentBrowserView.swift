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
    @Environment(MobileStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.displayScale) private var displayScale

    @State private var status: Companion.BrowserStatus?
    @State private var frameImage: UIImage?
    @State private var frameSeq = 0
    /// Optimistic tab selection while a `selectTab` / `newTab` round-trip is in flight, preventing
    /// the background frame poll or 3s status sync from snapping back to the previous tab.
    @State private var pendingTabID: String?
    @State private var viewportSize = CGSize(width: 1440, height: 960)
    @State private var urlDraft = ""
    @FocusState private var urlFocused: Bool

    @State private var tabsExpanded = false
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
    @State private var textInput = ""
    @FocusState private var inputFocused: Bool

    // Portrait Duo laptop deck state
    @State private var division: CGRect?
    @State private var deckEnabled = true
    @State private var showingSystemInput = false
    @State private var cursorCDP = CGPoint(x: 720, y: 480)
    @State private var cursorVisible = false
    @State private var cursorClicking = false
    @State private var leftMouseHeld = false
    @State private var lastMoveSend = Date.distantPast
    @State private var lastTrackpadScrollSend = Date.distantPast
    @State private var trackpadScrollAccum = CGSize.zero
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
    @State private var tapRipple: CGPoint?

    @State private var scrollAccumulator = CGSize.zero
    @State private var lastScrollSend = Date.distantPast
    @State private var lastDragLocation: CGPoint?
    @State private var dismissDragY: CGFloat = 0

    private var isRunning: Bool { status?.isRunning == true }
    private var activeTabID: String? {
        if let pending = pendingTabID, pending != "__new__" { return pending }
        return status?.selectedTabID
    }
    private var sessionTitle: String {
        if let id = store.agentBrowserChatID,
           let chat = store.chatList?.groups.flatMap(\.chats).first(where: { $0.id == id }) {
            return chat.worktreeBranch ?? chat.project ?? chat.title
        }
        return "Agent Browser"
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
            let isPortraitDuo = fold != nil || (sizeClass == .regular && totalH > totalW)
            let showDeck = isPortraitDuo && deckEnabled && !urlFocused && !showingSystemInput
            let regularFullBleed = sizeClass == .regular
            // Fill the screen edge to edge (including across the Duo's trailing rail strip) and
            // hide the status bar, while keeping top header controls clear of rounded corners and
            // any hardware camera cutout.
            let topPad: CGFloat = regularFullBleed ? 8 : max(8, insets.top + 2)
            let leadingPad: CGFloat = max(regularFullBleed ? 14 : 8, insets.leading)
            let trailingPad: CGFloat = regularFullBleed
                ? max(insets.top >= 40 ? 64 : 14, insets.trailing)
                : max(10, insets.trailing)
            let titleSidePad = min(max(leadingPad, trailingPad), totalW * 0.22)
            let bottomLeadingPad: CGFloat = insets.leading >= 40 ? 14 : max(10, insets.leading)
            let bottomTrailingPad: CGFloat = insets.trailing >= 40 ? 14 : max(10, insets.trailing)
            let titleRowHeight: CGFloat = 28
            let headerHeight: CGFloat = topPad + titleRowHeight + 36
            let deckBottomPad = max(10, insets.bottom * 0.45)

            VStack(spacing: 0) {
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
                    tabbedViewport(alignTop: false, leadingInset: insets.leading)
                    if showingSystemInput || showingKeyboardBar {
                        Divider()
                        keyboardInputBar
                    }
                    if !isPortraitDuo {
                        Divider()
                        bottomBar(leadingPadding: bottomLeadingPad, trailingPadding: bottomTrailingPad)
                            .padding(.bottom, insets.bottom)
                            .background(Color(uiColor: .secondarySystemBackground))
                    } else {
                        Color.clear.frame(height: insets.bottom)
                    }
                }
            }
            .background(Color(uiColor: .systemBackground))
            .offset(y: dismissDragY)
            .background(Color.black.opacity(max(0, 1 - Double(dismissDragY / 420))).ignoresSafeArea())
        }
        .background { BrowserDivisionProbe(division: $division).allowsHitTesting(false) }
        .ignoresSafeArea(.container, edges: .all)
        .statusBarHidden(true)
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
            store.agentBrowserChatID = nil
            store.agentBrowserPendingURL = nil
            Task { await store.browserDetach() }
        }
        .onChange(of: store.agentBrowserPendingURL) { _, target in
            guard let target, !target.isEmpty else { return }
            store.agentBrowserPendingURL = nil
            Task { await openPendingURL(target) }
        }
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
                        dismiss()
                    } else {
                        withAnimation(.snappy(duration: 0.22)) { dismissDragY = 0 }
                    }
                }
        )
    }

    private func topBar(laptopMode: Bool, deckShown: Bool, leadingPadding: CGFloat, trailingPadding: CGFloat) -> some View {
        HStack(spacing: laptopMode ? 5 : 8) {
            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.body.weight(.semibold))
                    .frame(width: 30, height: 30)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Close Agent Browser")

            if laptopMode {
                Button { sendAction(.init(kind: "back", tabID: status?.selectedTabID)) } label: {
                    Image(systemName: "chevron.left").font(.body).frame(width: 26, height: 30)
                }
                .disabled(!(status?.canGoBack ?? false) || !isRunning)
                .accessibilityLabel("Back")

                Button { sendAction(.init(kind: "forward", tabID: status?.selectedTabID)) } label: {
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
                        sendAction(.init(kind: "navigate", tabID: status?.selectedTabID, url: target))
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
                sendAction(.init(kind: "reload", tabID: status?.selectedTabID))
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
                            sendAction(.init(kind: "navigate", tabID: status?.selectedTabID, url: site.url))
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
                    inputFocused = false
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

    private func viewportArea(alignTop: Bool) -> some View {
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
                GeometryReader { geo in
                    let fitted = aspectFitRect(imageSize: frameImage?.size ?? viewportSize, in: geo.size, alignTop: alignTop)
                    ZStack {
                        if let image = frameImage {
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

                        if cursorVisible, frameImage != nil {
                            let pt = screenPoint(from: cursorCDP, fitted: fitted)
                            BrowserPointerView(clicking: cursorClicking, dragging: leftMouseHeld)
                                .position(x: pt.x, y: pt.y)
                                .allowsHitTesting(false)
                        }

                        if let ripple = tapRipple {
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
                    .onAppear {
                        updateViewportContainer(geo.size)
                    }
                    .onChange(of: geo.size) { _, next in
                        updateViewportContainer(next)
                    }
                    .onChange(of: isRunning) { _, running in
                        if running {
                            lastSentViewport = nil
                            scheduleViewportSync(immediate: true)
                        }
                    }
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { value in
                                handleDragChanged(value, fitted: fitted)
                            }
                            .onEnded { value in
                                handleDragEnded(value, fitted: fitted)
                            }
                    )
                    .simultaneousGesture(
                        MagnificationGesture()
                            .onChanged { value in
                                zoomScale = min(3.5, max(1.0, baseZoomScale * value))
                                if zoomScale <= 1.02 { panOffset = .zero }
                            }
                            .onEnded { _ in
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
                }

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
                            inputFocused = false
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
                    onDictate: {
                        showingSystemInput = true
                        inputFocused = true
                    }
                )
                .frame(maxWidth: .infinity)
                .frame(height: keyboardH)

                BrowserTrackpadView(
                    enabled: isRunning,
                    showHint: !trackpadHintDismissed,
                    isHoldingLeft: leftMouseHeld,
                    onMove: { delta in handleTrackpadMove(delta) },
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
                sendAction(.init(kind: "selectAll", tabID: status?.selectedTabID))
            }
            deckPill("Undo", icon: "arrow.uturn.backward") {
                sendAction(.init(kind: "key", tabID: status?.selectedTabID, key: "z", code: "KeyZ", vk: 90, modifiers: 4, commands: ["undo"]))
            }

            Spacer(minLength: 4)

            deckPill("Esc", icon: nil) {
                sendAction(.init(kind: "key", tabID: status?.selectedTabID, key: "Escape", code: "Escape", vk: 27))
            }
            deckIconPill("arrow.left", label: "Left") {
                sendAction(.init(kind: "key", tabID: status?.selectedTabID, key: "ArrowLeft", code: "ArrowLeft", vk: 37))
            }
            deckIconPill("arrow.up", label: "Up") {
                sendAction(.init(kind: "key", tabID: status?.selectedTabID, key: "ArrowUp", code: "ArrowUp", vk: 38))
            }
            deckIconPill("arrow.down", label: "Down") {
                sendAction(.init(kind: "key", tabID: status?.selectedTabID, key: "ArrowDown", code: "ArrowDown", vk: 40))
            }
            deckIconPill("arrow.right", label: "Right") {
                sendAction(.init(kind: "key", tabID: status?.selectedTabID, key: "ArrowRight", code: "ArrowRight", vk: 39))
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

    private var keyboardInputBar: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                TextField("Type, dictate, or AutoFill to page…", text: $textInput)
                    .font(.subheadline)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.send)
                    .focused($inputFocused)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(Color(uiColor: .secondarySystemFill), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .onSubmit { sendTypedText(pressEnter: true) }

                Button {
                    sendTypedText(pressEnter: false)
                } label: {
                    Text("Send")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        .foregroundStyle(.white)
                }
                .disabled(textInput.isEmpty)

                if showingSystemInput {
                    Button("Done") {
                        inputFocused = false
                        showingSystemInput = false
                    }
                    .font(.subheadline.weight(.medium))
                }
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    quickKeyButton("Paste", icon: "doc.on.clipboard") { pasteToPage() }
                    quickKeyButton("Enter", icon: "return") {
                        sendAction(.init(kind: "key", tabID: status?.selectedTabID, key: "Enter", code: "Enter", vk: 13))
                    }
                    quickKeyButton("Backspace", icon: "delete.left") {
                        sendAction(.init(kind: "key", tabID: status?.selectedTabID, key: "Backspace", code: "Backspace", vk: 8))
                    }
                    quickKeyButton("Tab", icon: "arrow.right.to.line") {
                        sendAction(.init(kind: "key", tabID: status?.selectedTabID, key: "Tab", code: "Tab", vk: 9))
                    }
                    quickKeyButton("Esc", icon: nil) {
                        sendAction(.init(kind: "key", tabID: status?.selectedTabID, key: "Escape", code: "Escape", vk: 27))
                    }
                    quickKeyButton("Select All", icon: nil) {
                        sendAction(.init(kind: "selectAll", tabID: status?.selectedTabID))
                    }
                    quickKeyButton("Copy", icon: "doc.on.doc") { copyFromPage() }
                }
            }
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
            Button { sendAction(.init(kind: "back", tabID: status?.selectedTabID)) } label: {
                Image(systemName: "chevron.left").frame(width: 40, height: 34)
            }
            .disabled(!(status?.canGoBack ?? false) || !isRunning)

            Button { sendAction(.init(kind: "forward", tabID: status?.selectedTabID)) } label: {
                Image(systemName: "chevron.right").frame(width: 40, height: 34)
            }
            .disabled(!(status?.canGoForward ?? false) || !isRunning)

            Spacer()

            Button {
                withAnimation(.snappy(duration: 0.2)) {
                    showingKeyboardBar.toggle()
                    if showingKeyboardBar { inputFocused = true } else { inputFocused = false }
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
                sendAction(.init(kind: "scroll", tabID: status?.selectedTabID, x: Double(viewportSize.width / 2), y: Double(viewportSize.height / 2), deltaX: 0, deltaY: -360))
            } label: {
                Image(systemName: "arrow.up").frame(width: 34, height: 34)
            }
            .disabled(!isRunning)

            Button {
                sendAction(.init(kind: "scroll", tabID: status?.selectedTabID, x: Double(viewportSize.width / 2), y: Double(viewportSize.height / 2), deltaX: 0, deltaY: 360))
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

    private func tabbedViewport(alignTop: Bool, leadingInset: CGFloat = 0) -> some View {
        GeometryReader { area in
            ZStack(alignment: .leading) {
                viewportArea(alignTop: alignTop)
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
        guard isRunning, let spec = targetViewportSpec(for: viewportContainerSize, mobile: mobileSiteMode) else { return }
        let dprKey = Int(((spec.deviceScaleFactor ?? 2.0) * 10).rounded())
        let key = "\(spec.width)x\(spec.height)@\(dprKey)\(spec.mobile ? "m" : "d")"
        guard key != lastSentViewport else { return }
        viewportSyncTask?.cancel()
        viewportSyncTask = Task { @MainActor in
            if !immediate {
                try? await Task.sleep(for: .milliseconds(120))
            }
            guard !Task.isCancelled, isRunning else { return }
            lastSentViewport = key
            viewportSize = CGSize(width: spec.width, height: spec.height)
            cursorCDP = CGPoint(
                x: min(max(0, cursorCDP.x), viewportSize.width),
                y: min(max(0, cursorCDP.y), viewportSize.height)
            )
            do {
                let resp = try await store.browserSetViewport(spec)
                if let next = resp.status { status = next }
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
            frameImage = nil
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
        frameImage = nil
        frameSeq = 0
        Task {
            do {
                let resp = try await store.browserAction(.init(kind: "selectTab", tabID: tab.id))
                if let next = resp.status { status = next }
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
        frameImage = nil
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
                if let next = resp.status { status = next }
                if pendingTabID == "__new__" { pendingTabID = nil }
                frameSeq = 0
            } catch {
                if pendingTabID == "__new__" { pendingTabID = nil }
                showToast(error.localizedDescription)
            }
        }
    }

    private func closeBrowserTab(_ id: String) {
        if id == activeTabID { frameImage = nil; frameSeq = 0 }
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
                sendAction(.init(kind: "selectAll", tabID: status?.selectedTabID))
                return
            case "z":
                let command = shift ? "redo" : "undo"
                sendAction(.init(kind: "key", tabID: status?.selectedTabID, key: "z", code: "KeyZ", vk: 90, modifiers: mods, commands: [command]))
                return
            case "x":
                sendAction(.init(kind: "key", tabID: status?.selectedTabID, key: "x", code: "KeyX", vk: 88, modifiers: mods, commands: ["cut"]))
                return
            case "r":
                sendAction(.init(kind: "reload", tabID: status?.selectedTabID))
                return
            case "l":
                urlFocused = true
                return
            case "t":
                frameSeq = 0
                sendAction(.init(kind: "newTab", url: "about:blank"))
                return
            case "[":
                sendAction(.init(kind: "back", tabID: status?.selectedTabID))
                return
            case "]":
                sendAction(.init(kind: "forward", tabID: status?.selectedTabID))
                return
            default:
                break
            }
        }

        if !cmd && !ctrl && !alt && event.vk == 0, let text = event.text, !text.isEmpty {
            sendAction(.init(kind: "insertText", tabID: status?.selectedTabID, text: text))
            return
        }

        sendAction(.init(
            kind: "key",
            tabID: status?.selectedTabID,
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
        if !cursorVisible {
            cursorVisible = true
            if cursorCDP == .zero {
                cursorCDP = CGPoint(x: viewportSize.width / 2, y: viewportSize.height / 2)
            }
        }
        // Subtle velocity-based pointer acceleration so slow moves are pixel-precise and fast flicks cross the page.
        let speed = hypot(delta.width, delta.height)
        let gain: CGFloat = speed < 3 ? 1.55 : min(3.2, 1.55 + (speed - 3) * 0.08)
        let nx = min(max(0, cursorCDP.x + delta.width * gain), viewportSize.width)
        let ny = min(max(0, cursorCDP.y + delta.height * gain), viewportSize.height)
        cursorCDP = CGPoint(x: nx, y: ny)

        let now = Date()
        if now.timeIntervalSince(lastMoveSend) >= 0.035 {
            lastMoveSend = now
            sendAction(.init(
                kind: "move",
                tabID: status?.selectedTabID,
                x: Double(nx),
                y: Double(ny),
                button: leftMouseHeld ? "left" : "none"
            ))
        }
    }

    private func handleTrackpadTap(clickCount: Int) {
        guard isRunning else { return }
        if !trackpadHintDismissed { trackpadHintDismissed = true }
        cursorVisible = true
        pulseCursor()
        sendAction(.init(
            kind: "tap",
            tabID: status?.selectedTabID,
            x: Double(cursorCDP.x),
            y: Double(cursorCDP.y),
            clickCount: clickCount
        ))
    }

    private func handleTrackpadRightClick() {
        guard isRunning else { return }
        if !trackpadHintDismissed { trackpadHintDismissed = true }
        cursorVisible = true
        pulseCursor()
        sendAction(.init(
            kind: "rightClick",
            tabID: status?.selectedTabID,
            x: Double(cursorCDP.x),
            y: Double(cursorCDP.y)
        ))
    }

    private func handleTrackpadLeftButton(down: Bool) {
        guard isRunning else { return }
        if !trackpadHintDismissed { trackpadHintDismissed = true }
        cursorVisible = true
        leftMouseHeld = down
        if down { pulseCursor() }
        sendAction(.init(
            kind: down ? "mouseDown" : "mouseUp",
            tabID: status?.selectedTabID,
            x: Double(cursorCDP.x),
            y: Double(cursorCDP.y),
            clickCount: 1,
            button: "left"
        ))
    }

    private func handleTrackpadScroll(_ delta: CGSize) {
        guard isRunning else { return }
        if !trackpadHintDismissed { trackpadHintDismissed = true }
        cursorVisible = true
        trackpadScrollAccum.width += delta.width
        trackpadScrollAccum.height += delta.height
        let now = Date()
        if now.timeIntervalSince(lastTrackpadScrollSend) >= 0.05 {
            let sendDX = -Double(trackpadScrollAccum.width * 2.2)
            let sendDY = -Double(trackpadScrollAccum.height * 2.2)
            trackpadScrollAccum = .zero
            lastTrackpadScrollSend = now
            sendAction(.init(
                kind: "scroll",
                tabID: status?.selectedTabID,
                x: Double(cursorCDP.x),
                y: Double(cursorCDP.y),
                deltaX: sendDX,
                deltaY: sendDY
            ))
        }
    }

    private func pulseCursor() {
        cursorClicking = true
        Task {
            try? await Task.sleep(for: .milliseconds(160))
            cursorClicking = false
        }
    }

    private func pasteToPage() {
        if let clip = UIPasteboard.general.string, !clip.isEmpty {
            sendAction(.init(kind: "insertText", tabID: status?.selectedTabID, text: clip))
            showToast("Pasted to page")
        } else {
            showToast("Clipboard is empty")
        }
    }

    private func copyFromPage() {
        Task {
            if let resp = try? await store.browserAction(.init(kind: "copy", tabID: status?.selectedTabID)),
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

    private func handleDragChanged(_ value: DragGesture.Value, fitted: CGRect) {
        let distance = hypot(value.translation.width, value.translation.height)
        guard distance > 8 else { return }
        if zoomScale > 1.05 {
            panOffset = CGSize(width: basePanOffset.width + value.translation.width,
                               height: basePanOffset.height + value.translation.height)
            return
        }
        let prev = lastDragLocation ?? value.startLocation
        let dx = value.location.x - prev.x
        let dy = value.location.y - prev.y
        lastDragLocation = value.location
        scrollAccumulator.width += dx
        scrollAccumulator.height += dy
        let now = Date()
        if now.timeIntervalSince(lastScrollSend) >= 0.08,
           let pt = cdpPoint(from: value.location, fitted: fitted) {
            let scaleX = viewportSize.width / max(1, fitted.width)
            let scaleY = viewportSize.height / max(1, fitted.height)
            let sendDX = -Double(scrollAccumulator.width * scaleX)
            let sendDY = -Double(scrollAccumulator.height * scaleY)
            scrollAccumulator = .zero
            lastScrollSend = now
            sendAction(.init(kind: "scroll", tabID: status?.selectedTabID, x: Double(pt.x), y: Double(pt.y), deltaX: sendDX, deltaY: sendDY))
        }
    }

    private func handleDragEnded(_ value: DragGesture.Value, fitted: CGRect) {
        lastDragLocation = nil
        scrollAccumulator = .zero
        let distance = hypot(value.translation.width, value.translation.height)
        if zoomScale > 1.05, distance > 8 {
            basePanOffset = panOffset
            return
        }
        if distance <= 10, let pt = cdpPoint(from: value.location, fitted: fitted) {
            urlFocused = false
            cursorCDP = pt
            tapRipple = value.location
            Task {
                try? await Task.sleep(for: .milliseconds(260))
                tapRipple = nil
            }
            sendAction(.init(kind: "tap", tabID: status?.selectedTabID, x: Double(pt.x), y: Double(pt.y), clickCount: 1))
        }
    }

    // MARK: - Networking & Loops

    private func runSessionLoop() async {
        await loadStatus(preferredChat: store.agentBrowserChatID)
        if isRunning { scheduleViewportSync(immediate: true) }
        if let target = store.agentBrowserPendingURL, !target.isEmpty {
            store.agentBrowserPendingURL = nil
            await openPendingURL(target)
        }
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
                        if let img = result.image { frameImage = img }
                        frameSeq = result.seq
                        if result.viewportWidth > 0, result.viewportHeight > 0 {
                            viewportSize = CGSize(width: result.viewportWidth, height: result.viewportHeight)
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
            status = next
            errorMessage = nil
            if !next.isRunning {
                frameImage = nil
                frameSeq = 0
            } else if next.viewportWidth > 0, next.viewportHeight > 0 {
                viewportSize = CGSize(width: next.viewportWidth, height: next.viewportHeight)
            }
        } catch is CancellationError {
            return
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func openPendingURL(_ targetURL: String) async {
        urlDraft = targetURL
        if !isRunning {
            starting = true
            defer { starting = false }
            do {
                let next = try await store.browserStart(chat: store.agentBrowserChatID)
                status = next
                frameSeq = 0
            } catch {
                errorMessage = error.localizedDescription
                return
            }
        }
        guard isRunning else { return }
        let action: Companion.BrowserActionRequest
        if let tabID = status?.selectedTabID, !tabID.isEmpty {
            action = .init(kind: "navigate", tabID: tabID, url: targetURL)
        } else {
            action = .init(kind: "newTab", url: targetURL)
        }
        do {
            let resp = try await store.browserAction(action)
            if let next = resp.status { status = next }
            frameSeq = 0
        } catch {
            showToast(error.localizedDescription)
        }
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

    private func sendTypedText(pressEnter: Bool) {
        let text = textInput
        textInput = ""
        Task {
            if !text.isEmpty {
                _ = try? await store.browserAction(.init(kind: "insertText", tabID: status?.selectedTabID, text: text))
            }
            if pressEnter {
                _ = try? await store.browserAction(.init(kind: "key", tabID: status?.selectedTabID, key: "Enter", code: "Enter", vk: 13))
            }
        }
    }

    private func sendAction(_ action: Companion.BrowserActionRequest) {
        Task {
            do {
                let resp = try await store.browserAction(action)
                if let next = resp.status { status = next }
            } catch {
                showToast(error.localizedDescription)
            }
        }
    }

    private func showToast(_ text: String) {
        toastText = text
        Task {
            try? await Task.sleep(for: .seconds(1.6))
            if toastText == text { toastText = nil }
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

// MARK: - Fold Division Probe

/// Reads an active physical hinge on iPhone Duo so bent laptop posture aligns browser & deck to the fold.
private struct BrowserDivisionProbe: UIViewRepresentable {
    @Binding var division: CGRect?

    func makeUIView(context: Context) -> Probe {
        let probe = Probe()
        probe.report = { frame in if division != frame { division = frame } }
        return probe
    }

    func updateUIView(_ probe: Probe, context: Context) {
        probe.report = { frame in if division != frame { division = frame } }
    }

    final class Probe: UIView {
        var report: (CGRect?) -> Void = { _ in }
        private var timer: Timer?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            timer?.invalidate()
            guard window != nil else { return }
            timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.check() }
            }
        }

        override func layoutSubviews() { super.layoutSubviews(); check() }

        private func check() {
            var frame: CGRect?
            var margins = UIEdgeInsets.zero
            if #available(iOS 27.1, *), let region = reservedRegions(kind: .division).first(where: \.isActive) {
                frame = region.frame
                margins = region.margins
            }
            let value = frame.map { $0.inset(by: margins) }
            DispatchQueue.main.async { [weak self] in self?.report(value) }
        }
    }
}

// MARK: - Native-Matched Multi-Touch Duo Keyboard

private struct DeckKeyEvent {
    let key: String
    let code: String
    let vk: Int
    let text: String?
    let modifiers: Int
}

private struct MultiTouchKeyboardView: UIViewRepresentable {
    let enabled: Bool
    let onKey: (DeckKeyEvent) -> Void
    let onDictate: () -> Void

    func makeUIView(context: Context) -> KeyboardSurfaceView {
        let view = KeyboardSurfaceView()
        view.onKey = onKey
        view.onDictate = onDictate
        view.isUserInteractionEnabled = enabled
        view.alpha = enabled ? 1.0 : 0.45
        return view
    }

    func updateUIView(_ uiView: KeyboardSurfaceView, context: Context) {
        uiView.onKey = onKey
        uiView.onDictate = onDictate
        uiView.isUserInteractionEnabled = enabled
        uiView.alpha = enabled ? 1.0 : 0.45
    }
}

private final class KeyboardSurfaceView: UIView {
    var onKey: (DeckKeyEvent) -> Void = { _ in }
    var onDictate: () -> Void = {}

    private enum Page { case letters, numbers, symbols }

    private enum KeyKind {
        case letter(String, vk: Int)
        case symbol(String, code: String, vk: Int)
        case shift
        case backspace
        case switchPage(label: String, to: Page)
        case tab
        case space
        case dictate
        case enter
    }

    private struct PlacedKey {
        let id: String
        let rect: CGRect
        let kind: KeyKind
    }

    private static let letterRow1: [(String, Int)] = [
        ("q", 81), ("w", 87), ("e", 69), ("r", 82), ("t", 84),
        ("y", 89), ("u", 85), ("i", 73), ("o", 79), ("p", 80),
    ]
    private static let letterRow2: [(String, Int)] = [
        ("a", 65), ("s", 83), ("d", 68), ("f", 70), ("g", 71),
        ("h", 72), ("j", 74), ("k", 75), ("l", 76),
    ]
    private static let letterRow3: [(String, Int)] = [
        ("z", 90), ("x", 88), ("c", 67), ("v", 86), ("b", 66), ("n", 78), ("m", 77),
    ]

    private static let numberRow1: [(String, String, Int)] = [
        ("1", "Digit1", 49), ("2", "Digit2", 50), ("3", "Digit3", 51), ("4", "Digit4", 52), ("5", "Digit5", 53),
        ("6", "Digit6", 54), ("7", "Digit7", 55), ("8", "Digit8", 56), ("9", "Digit9", 57), ("0", "Digit0", 48),
    ]
    private static let numberRow2: [(String, String, Int)] = [
        ("-", "Minus", 189), ("/", "Slash", 191), (":", "Semicolon", 186), (";", "Semicolon", 186),
        ("(", "Digit9", 57), (")", "Digit0", 48), ("$", "Digit4", 52), ("&", "Digit7", 55),
        ("@", "Digit2", 50), ("\"", "Quote", 222),
    ]
    private static let symbolRow1: [(String, String, Int)] = [
        ("[", "BracketLeft", 219), ("]", "BracketRight", 221), ("{", "BracketLeft", 219), ("}", "BracketRight", 221),
        ("#", "Digit3", 51), ("%", "Digit5", 53), ("^", "Digit6", 54), ("*", "Digit8", 56),
        ("+", "Equal", 187), ("=", "Equal", 187),
    ]
    private static let symbolRow2: [(String, String, Int)] = [
        ("_", "Minus", 189), ("\\", "Backslash", 220), ("|", "Backslash", 220), ("~", "Backquote", 192),
        ("<", "Comma", 188), (">", "Period", 190), ("€", "Euro", 0), ("£", "Pound", 0),
        ("¥", "Yen", 0), ("•", "Bullet", 0),
    ]
    private static let punctRow3: [(String, String, Int)] = [
        (".", "Period", 190), (",", "Comma", 188), ("?", "Slash", 191), ("!", "Digit1", 49), ("'", "Quote", 222),
    ]

    private var page: Page = .letters
    private var placed: [PlacedKey] = []
    private var activeTouches: [UITouch: String] = [:]
    private var shiftHeld = false
    private var shiftSticky = false
    private var shiftUsedWhileHeld = false
    private var capsLock = false
    private var lastShiftTapAt = Date.distantPast

    private var repeatDelayTimer: Timer?
    private var repeatTimer: Timer?
    private var repeatingKeyID: String?

    private let haptic = UIImpactFeedbackGenerator(style: .light)

    override init(frame: CGRect) {
        super.init(frame: frame)
        isMultipleTouchEnabled = true
        backgroundColor = .clear
        contentMode = .redraw
        haptic.prepare()
    }

    required init?(coder: NSCoder) { fatalError() }

    private var isUppercase: Bool {
        shiftHeld || shiftSticky || capsLock
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        rebuildLayout()
        setNeedsDisplay()
    }

    /// Replicates the exact measured native iOS 27 Duo portrait keyboard geometry:
    /// 4 equal rows (103px keys / 31px gaps), 2.77% side margins, 8.12% key width, 1.47% gap.
    private func rebuildLayout() {
        placed.removeAll()
        let W = bounds.width
        let H = bounds.height
        guard W > 10, H > 10 else { return }

        let gapY = H * (31.0 / 505.0)
        let rowH = (H - gapY * 3.0) / 4.0
        let y0: CGFloat = 0
        let y1 = rowH + gapY
        let y2 = (rowH + gapY) * 2
        let y3 = (rowH + gapY) * 3

        let marginX = W * 0.0277
        let gapX = W * 0.0147
        let keyW = (W - 2 * marginX - 9 * gapX) / 10.0
        let pitch = keyW + gapX

        switch page {
        case .letters:
            // Row 1: q..p (10 keys)
            for (i, (ch, vk)) in Self.letterRow1.enumerated() {
                let x = marginX + CGFloat(i) * pitch
                placed.append(PlacedKey(id: "L_\(ch)", rect: CGRect(x: x, y: y0, width: keyW, height: rowH), kind: .letter(ch, vk: vk)))
            }
            // Row 2: a..l (9 keys, exact half-pitch inset)
            let row2Start = marginX + pitch * 0.5
            for (i, (ch, vk)) in Self.letterRow2.enumerated() {
                let x = row2Start + CGFloat(i) * pitch
                placed.append(PlacedKey(id: "L_\(ch)", rect: CGRect(x: x, y: y1, width: keyW, height: rowH), kind: .letter(ch, vk: vk)))
            }
            // Row 3: Shift + z..m + Backspace (exact native alignment: z directly under s, m under k)
            let actionW = W * 0.1098
            placed.append(PlacedKey(id: "Shift", rect: CGRect(x: marginX, y: y2, width: actionW, height: rowH), kind: .shift))
            let row3Start = marginX + pitch * 1.5
            for (i, (ch, vk)) in Self.letterRow3.enumerated() {
                let x = row3Start + CGFloat(i) * pitch
                placed.append(PlacedKey(id: "L_\(ch)", rect: CGRect(x: x, y: y2, width: keyW, height: rowH), kind: .letter(ch, vk: vk)))
            }
            placed.append(PlacedKey(id: "Backspace", rect: CGRect(x: W - marginX - actionW, y: y2, width: actionW, height: rowH), kind: .backspace))

        case .numbers, .symbols:
            let r1 = (page == .numbers) ? Self.numberRow1 : Self.symbolRow1
            let r2 = (page == .numbers) ? Self.numberRow2 : Self.symbolRow2
            for (i, (ch, code, vk)) in r1.enumerated() {
                let x = marginX + CGFloat(i) * pitch
                placed.append(PlacedKey(id: "S1_\(i)", rect: CGRect(x: x, y: y0, width: keyW, height: rowH), kind: .symbol(ch, code: code, vk: vk)))
            }
            for (i, (ch, code, vk)) in r2.enumerated() {
                let x = marginX + CGFloat(i) * pitch
                placed.append(PlacedKey(id: "S2_\(i)", rect: CGRect(x: x, y: y1, width: keyW, height: rowH), kind: .symbol(ch, code: code, vk: vk)))
            }
            let actionW = W * 0.1098
            let toggleLabel = (page == .numbers) ? "#+=" : "123"
            let toggleTarget: Page = (page == .numbers) ? .symbols : .numbers
            placed.append(PlacedKey(id: "SubPage", rect: CGRect(x: marginX, y: y2, width: actionW, height: rowH), kind: .switchPage(label: toggleLabel, to: toggleTarget)))
            let innerLeft = marginX + actionW + gapX * 1.6
            let innerRight = W - marginX - actionW - gapX * 1.6
            let punctW = (innerRight - innerLeft - gapX * 4.0) / 5.0
            for (i, (ch, code, vk)) in Self.punctRow3.enumerated() {
                let x = innerLeft + CGFloat(i) * (punctW + gapX)
                placed.append(PlacedKey(id: "P_\(i)", rect: CGRect(x: x, y: y2, width: punctW, height: rowH), kind: .symbol(ch, code: code, vk: vk)))
            }
            placed.append(PlacedKey(id: "Backspace", rect: CGRect(x: W - marginX - actionW, y: y2, width: actionW, height: rowH), kind: .backspace))
        }

        // Row 4: exact native 5-key bottom row (123/ABC | Tab | Space | Mic | Return)
        let pageLabel = (page == .letters) ? "123" : "ABC"
        let pageTarget: Page = (page == .letters) ? .numbers : .letters
        placed.append(PlacedKey(id: "Page", rect: CGRect(x: W * 0.0277, y: y3, width: W * 0.1194, height: rowH), kind: .switchPage(label: pageLabel, to: pageTarget)))
        placed.append(PlacedKey(id: "Tab", rect: CGRect(x: W * 0.1620, y: y3, width: W * 0.0753, height: rowH), kind: .tab))
        placed.append(PlacedKey(id: "Space", rect: CGRect(x: W * 0.2516, y: y3, width: W * 0.4961, height: rowH), kind: .space))
        placed.append(PlacedKey(id: "Dictate", rect: CGRect(x: W * 0.7626, y: y3, width: W * 0.0746, height: rowH), kind: .dictate))
        placed.append(PlacedKey(id: "Enter", rect: CGRect(x: W * 0.8522, y: y3, width: W * 0.1201, height: rowH), kind: .enter))
    }

    override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext() else { return }
        let pressedIDs = Set(activeTouches.values)

        for item in placed {
            let pressed = pressedIDs.contains(item.id)
            let radius = min(13.0, item.rect.height * 0.24)
            let path = UIBezierPath(roundedRect: item.rect, cornerRadius: radius)

            let fillColor: UIColor
            let fgColor: UIColor
            switch item.kind {
            case .letter, .symbol, .space:
                fillColor = pressed ? UIColor(white: 0.44, alpha: 1) : UIColor(white: 0.275, alpha: 1)
                fgColor = .white
            case .shift:
                if isUppercase {
                    fillColor = pressed ? UIColor(white: 0.80, alpha: 1) : UIColor(white: 0.94, alpha: 1)
                    fgColor = .black
                } else {
                    fillColor = pressed ? UIColor(white: 0.36, alpha: 1) : UIColor(white: 0.19, alpha: 1)
                    fgColor = .white
                }
            case .backspace, .switchPage, .tab, .dictate, .enter:
                fillColor = pressed ? UIColor(white: 0.36, alpha: 1) : UIColor(white: 0.19, alpha: 1)
                fgColor = .white
            }

            ctx.saveGState()
            // Subtle iOS keycap drop shadow
            ctx.setShadow(offset: CGSize(width: 0, height: 1), blur: 0.5, color: UIColor.black.withAlphaComponent(0.45).cgColor)
            fillColor.setFill()
            path.fill()
            ctx.setShadow(offset: .zero, blur: 0, color: nil)

            // Crisp hairline glass rim
            UIColor.white.withAlphaComponent(pressed ? 0.22 : 0.07).setStroke()
            path.lineWidth = 0.75
            path.stroke()

            let rowH = item.rect.height
            let letterFont = UIFont.systemFont(ofSize: max(20, rowH * 0.47), weight: .regular)
            let labelFont = UIFont.systemFont(ofSize: max(15, rowH * 0.33), weight: .regular)
            let symbolSize = max(17, rowH * 0.38)

            switch item.kind {
            case .letter(let ch, _):
                drawCentered(isUppercase ? ch.uppercased() : ch, in: item.rect, font: letterFont, color: fgColor)
            case .symbol(let ch, _, _):
                drawCentered(ch, in: item.rect, font: letterFont, color: fgColor)
            case .shift:
                let name = capsLock ? "capslock.fill" : (isUppercase ? "shift.fill" : "shift")
                drawSymbol(name, in: item.rect, pointSize: symbolSize, color: fgColor)
            case .backspace:
                drawSymbol(pressed ? "delete.left.fill" : "delete.left", in: item.rect, pointSize: symbolSize, color: fgColor)
            case .switchPage(let label, _):
                drawCentered(label, in: item.rect, font: labelFont, color: fgColor)
            case .tab:
                drawSymbol("arrow.right.to.line", in: item.rect, pointSize: symbolSize * 0.88, color: fgColor)
            case .space:
                break
            case .dictate:
                drawSymbol("mic", in: item.rect, pointSize: symbolSize * 0.92, color: fgColor)
            case .enter:
                drawSymbol("return.left", in: item.rect, pointSize: symbolSize * 0.95, color: fgColor)
            }
            ctx.restoreGState()
        }
    }

    private func drawCentered(_ string: String, in rect: CGRect, font: UIFont, color: UIColor) {
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        let size = (string as NSString).size(withAttributes: attrs)
        let origin = CGPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2)
        (string as NSString).draw(at: origin, withAttributes: attrs)
    }

    private func drawSymbol(_ name: String, in rect: CGRect, pointSize: CGFloat, color: UIColor) {
        let cfg = UIImage.SymbolConfiguration(pointSize: pointSize, weight: .regular)
        guard let img = UIImage(systemName: name, withConfiguration: cfg)?.withTintColor(color, renderingMode: .alwaysOriginal) else { return }
        let s = img.size
        img.draw(in: CGRect(x: rect.midX - s.width / 2, y: rect.midY - s.height / 2, width: s.width, height: s.height))
    }

    private func key(at point: CGPoint) -> PlacedKey? {
        if let exact = placed.first(where: { $0.rect.contains(point) }) { return exact }
        // Generous forgiving hit area across inter-key gaps, matching native iOS touch snapping.
        var best: (PlacedKey, CGFloat)?
        for item in placed {
            let expanded = item.rect.insetBy(dx: -10, dy: -10)
            guard expanded.contains(point) else { continue }
            let d = hypot(point.x - item.rect.midX, point.y - item.rect.midY)
            if best == nil || d < best!.1 { best = (item, d) }
        }
        return best?.0
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            guard let item = key(at: touch.location(in: self)) else { continue }
            activeTouches[touch] = item.id
            haptic.impactOccurred(intensity: 0.65)
            haptic.prepare()

            switch item.kind {
            case .shift:
                shiftHeld = true
                shiftUsedWhileHeld = false
            case .switchPage(_, let target):
                page = target
                shiftHeld = false
                shiftSticky = false
                rebuildLayout()
            case .dictate:
                onDictate()
            case .letter, .symbol, .backspace, .tab, .space, .enter:
                if shiftHeld { shiftUsedWhileHeld = true }
                fire(item)
                if isRepeatable(item) { startAutoRepeat(for: item) }
            }
        }
        setNeedsDisplay()
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        finishTouches(touches, cancelled: false)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        finishTouches(touches, cancelled: true)
    }

    private func finishTouches(_ touches: Set<UITouch>, cancelled: Bool) {
        for touch in touches {
            guard let keyID = activeTouches.removeValue(forKey: touch) else { continue }
            if repeatingKeyID == keyID { stopAutoRepeat() }
            if keyID == "Shift" {
                shiftHeld = false
                if !cancelled && !shiftUsedWhileHeld {
                    let now = Date()
                    if capsLock {
                        capsLock = false
                        shiftSticky = false
                        lastShiftTapAt = .distantPast
                    } else if now.timeIntervalSince(lastShiftTapAt) < 0.34 {
                        capsLock = true
                        shiftSticky = false
                        lastShiftTapAt = .distantPast
                    } else {
                        shiftSticky.toggle()
                        lastShiftTapAt = now
                    }
                }
                shiftUsedWhileHeld = false
            }
        }
        setNeedsDisplay()
    }

    private func isRepeatable(_ item: PlacedKey) -> Bool {
        switch item.kind {
        case .backspace, .space: return true
        default: return false
        }
    }

    private func startAutoRepeat(for item: PlacedKey) {
        stopAutoRepeat()
        repeatingKeyID = item.id
        repeatDelayTimer = Timer.scheduledTimer(withTimeInterval: 0.36, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.repeatingKeyID == item.id else { return }
                self.repeatTimer = Timer.scheduledTimer(withTimeInterval: 0.06, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self, self.repeatingKeyID == item.id else { return }
                        self.fire(item)
                    }
                }
            }
        }
    }

    private func stopAutoRepeat() {
        repeatDelayTimer?.invalidate()
        repeatDelayTimer = nil
        repeatTimer?.invalidate()
        repeatTimer = nil
        repeatingKeyID = nil
    }

    private func fire(_ item: PlacedKey) {
        switch item.kind {
        case .letter(let ch, let vk):
            let upper = isUppercase
            let out = upper ? ch.uppercased() : ch
            onKey(DeckKeyEvent(key: out, code: "Key\(ch.uppercased())", vk: vk, text: out, modifiers: upper ? 8 : 0))
            if shiftSticky {
                shiftSticky = false
                setNeedsDisplay()
            }

        case .symbol(let ch, let code, let vk):
            onKey(DeckKeyEvent(key: ch, code: code, vk: vk, text: ch, modifiers: 0))

        case .backspace:
            onKey(DeckKeyEvent(key: "Backspace", code: "Backspace", vk: 8, text: nil, modifiers: 0))

        case .tab:
            onKey(DeckKeyEvent(key: "Tab", code: "Tab", vk: 9, text: nil, modifiers: 0))

        case .space:
            onKey(DeckKeyEvent(key: " ", code: "Space", vk: 32, text: " ", modifiers: 0))
            if page != .letters {
                page = .letters
                rebuildLayout()
                setNeedsDisplay()
            }

        case .enter:
            onKey(DeckKeyEvent(key: "Enter", code: "Enter", vk: 13, text: "\r", modifiers: 0))

        case .shift, .switchPage, .dictate:
            break
        }
    }
}

// MARK: - Multi-Touch Glass Trackpad

private struct BrowserTrackpadView: UIViewRepresentable {
    let enabled: Bool
    let showHint: Bool
    let isHoldingLeft: Bool
    let onMove: (CGSize) -> Void
    let onTap: (Int) -> Void
    let onRightClick: () -> Void
    let onScroll: (CGSize) -> Void
    let onLeftButtonChanged: (Bool) -> Void

    func makeUIView(context: Context) -> TrackpadSurfaceView {
        let view = TrackpadSurfaceView()
        apply(to: view)
        return view
    }

    func updateUIView(_ uiView: TrackpadSurfaceView, context: Context) {
        apply(to: uiView)
    }

    private func apply(to view: TrackpadSurfaceView) {
        view.onMove = onMove
        view.onTap = onTap
        view.onRightClick = onRightClick
        view.onScroll = onScroll
        view.onLeftButtonChanged = onLeftButtonChanged
        view.isUserInteractionEnabled = enabled
        view.alpha = enabled ? 1.0 : 0.45
        view.updateAppearance(showHint: showHint, isHoldingLeft: isHoldingLeft)
    }
}

private final class TrackpadSurfaceView: UIView {
    var onMove: (CGSize) -> Void = { _ in }
    var onTap: (Int) -> Void = { _ in }
    var onRightClick: () -> Void = {}
    var onScroll: (CGSize) -> Void = { _ in }
    var onLeftButtonChanged: (Bool) -> Void = { _ in }

    private let clickBarHeight: CGFloat = 30
    private let hintLabel = UILabel()
    private let dividerLine = UIView()
    private let clickSplitLine = UIView()
    private let leftClickLabel = UILabel()
    private let rightClickLabel = UILabel()
    private let leftZoneHighlight = UIView()
    private let rightZoneHighlight = UIView()

    // Multi-touch state: click-bar touches are tracked separately from pad touches so you can hold
    // Left Click with one thumb while dragging on the trackpad with another finger.
    private var padTouches: [UITouch: CGPoint] = [:]
    private var padStartTime = Date.distantPast
    private var padMaxTouchCount = 0
    private var padTotalMovement: CGFloat = 0
    private var lastSingleTapAt = Date.distantPast
    private var pendingTapAndDrag = false
    private var tapAndDragActive = false

    private var leftButtonTouch: UITouch?
    private var rightButtonTouch: UITouch?

    private let haptic = UIImpactFeedbackGenerator(style: .light)

    override init(frame: CGRect) {
        super.init(frame: frame)
        isMultipleTouchEnabled = true
        backgroundColor = UIColor(white: 0.135, alpha: 1)
        layer.cornerRadius = 16
        layer.cornerCurve = .continuous
        layer.borderWidth = 1
        layer.borderColor = UIColor.white.withAlphaComponent(0.11).cgColor
        clipsToBounds = true
        haptic.prepare()

        hintLabel.text = "Trackpad · Tap to click · 2-finger scroll & right-click"
        hintLabel.font = .systemFont(ofSize: 12, weight: .medium)
        hintLabel.textColor = UIColor.white.withAlphaComponent(0.28)
        hintLabel.textAlignment = .center
        hintLabel.isUserInteractionEnabled = false
        addSubview(hintLabel)

        leftZoneHighlight.backgroundColor = UIColor.systemBlue.withAlphaComponent(0.24)
        leftZoneHighlight.alpha = 0
        leftZoneHighlight.isUserInteractionEnabled = false
        addSubview(leftZoneHighlight)

        rightZoneHighlight.backgroundColor = UIColor.white.withAlphaComponent(0.14)
        rightZoneHighlight.alpha = 0
        rightZoneHighlight.isUserInteractionEnabled = false
        addSubview(rightZoneHighlight)

        dividerLine.backgroundColor = UIColor.white.withAlphaComponent(0.09)
        dividerLine.isUserInteractionEnabled = false
        addSubview(dividerLine)

        clickSplitLine.backgroundColor = UIColor.white.withAlphaComponent(0.09)
        clickSplitLine.isUserInteractionEnabled = false
        addSubview(clickSplitLine)

        leftClickLabel.text = "Click / Hold to Drag"
        leftClickLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
        leftClickLabel.textColor = UIColor.white.withAlphaComponent(0.55)
        leftClickLabel.textAlignment = .center
        leftClickLabel.isUserInteractionEnabled = false
        addSubview(leftClickLabel)

        rightClickLabel.text = "Right Click"
        rightClickLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
        rightClickLabel.textColor = UIColor.white.withAlphaComponent(0.55)
        rightClickLabel.textAlignment = .center
        rightClickLabel.isUserInteractionEnabled = false
        addSubview(rightClickLabel)
    }

    required init?(coder: NSCoder) { fatalError() }

    func updateAppearance(showHint: Bool, isHoldingLeft: Bool) {
        hintLabel.isHidden = !showHint
        leftZoneHighlight.alpha = (isHoldingLeft || leftButtonTouch != nil) ? 1 : 0
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let padH = max(40, bounds.height - clickBarHeight)
        let splitX = bounds.width * 0.62

        hintLabel.frame = CGRect(x: 16, y: (padH - 20) / 2, width: bounds.width - 32, height: 20)
        dividerLine.frame = CGRect(x: 0, y: padH, width: bounds.width, height: 1)
        clickSplitLine.frame = CGRect(x: splitX, y: padH + 6, width: 1, height: clickBarHeight - 12)
        leftZoneHighlight.frame = CGRect(x: 0, y: padH, width: splitX, height: clickBarHeight)
        rightZoneHighlight.frame = CGRect(x: splitX, y: padH, width: bounds.width - splitX, height: clickBarHeight)
        leftClickLabel.frame = leftZoneHighlight.frame
        rightClickLabel.frame = rightZoneHighlight.frame
    }

    private func isInClickBar(_ point: CGPoint) -> Bool {
        point.y >= bounds.height - clickBarHeight
    }

    private func isRightClickZone(_ point: CGPoint) -> Bool {
        point.x >= bounds.width * 0.62
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            let loc = touch.location(in: self)
            if isInClickBar(loc) {
                if isRightClickZone(loc) {
                    if rightButtonTouch == nil {
                        rightButtonTouch = touch
                        rightZoneHighlight.alpha = 1
                        haptic.impactOccurred(intensity: 0.7)
                    }
                } else {
                    if leftButtonTouch == nil {
                        leftButtonTouch = touch
                        leftZoneHighlight.alpha = 1
                        haptic.impactOccurred(intensity: 0.7)
                        onLeftButtonChanged(true)
                    }
                }
                continue
            }

            if padTouches.isEmpty {
                padStartTime = Date()
                padMaxTouchCount = 0
                padTotalMovement = 0
                // Quick second touch: becomes click-and-drag if moved, or clean double-click if lifted.
                pendingTapAndDrag = Date().timeIntervalSince(lastSingleTapAt) < 0.30
            }
            padTouches[touch] = loc
            padMaxTouchCount = max(padMaxTouchCount, padTouches.count)
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        var movedPadTouches: [UITouch] = []
        for touch in touches where padTouches[touch] != nil {
            movedPadTouches.append(touch)
        }
        guard !movedPadTouches.isEmpty else { return }

        var sumDX: CGFloat = 0
        var sumDY: CGFloat = 0
        for touch in movedPadTouches {
            let prev = padTouches[touch] ?? touch.previousLocation(in: self)
            let curr = touch.location(in: self)
            sumDX += curr.x - prev.x
            sumDY += curr.y - prev.y
            padTouches[touch] = curr
        }
        let avgDX = sumDX / CGFloat(movedPadTouches.count)
        let avgDY = sumDY / CGFloat(movedPadTouches.count)
        padTotalMovement += hypot(avgDX, avgDY)

        if padTouches.count >= 2 {
            // Cancel tap-and-drag if a second finger lands for scrolling.
            pendingTapAndDrag = false
            if tapAndDragActive {
                tapAndDragActive = false
                onLeftButtonChanged(false)
            }
            onScroll(CGSize(width: avgDX, height: avgDY))
        } else {
            if pendingTapAndDrag, padTotalMovement >= 8 {
                pendingTapAndDrag = false
                tapAndDragActive = true
                onLeftButtonChanged(true)
            }
            onMove(CGSize(width: avgDX, height: avgDY))
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        finishTouches(touches, cancelled: false)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        finishTouches(touches, cancelled: true)
    }

    private func finishTouches(_ touches: Set<UITouch>, cancelled: Bool) {
        for touch in touches {
            if touch == leftButtonTouch {
                leftButtonTouch = nil
                leftZoneHighlight.alpha = 0
                onLeftButtonChanged(false)
                continue
            }
            if touch == rightButtonTouch {
                rightButtonTouch = nil
                rightZoneHighlight.alpha = 0
                if !cancelled { onRightClick() }
                continue
            }
            if padTouches.removeValue(forKey: touch) != nil, padTouches.isEmpty {
                let elapsed = Date().timeIntervalSince(padStartTime)
                let wasPendingDouble = pendingTapAndDrag
                pendingTapAndDrag = false
                if tapAndDragActive {
                    tapAndDragActive = false
                    onLeftButtonChanged(false)
                } else if !cancelled && padTotalMovement < 10 && elapsed < 0.28 {
                    haptic.impactOccurred(intensity: 0.65)
                    if padMaxTouchCount >= 2 {
                        onRightClick()
                    } else if wasPendingDouble {
                        lastSingleTapAt = .distantPast
                        onTap(2)
                    } else {
                        lastSingleTapAt = Date()
                        onTap(1)
                    }
                }
            }
        }
    }
}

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
