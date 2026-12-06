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

    @State private var status: Companion.BrowserStatus?
    @State private var frameImage: UIImage?
    @State private var frameSeq = 0
    @State private var viewportSize = CGSize(width: 1440, height: 960)
    @State private var urlDraft = ""
    @FocusState private var urlFocused: Bool

    @State private var showingTabs = false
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

    // Touch zoom/pan state (1× = aspect-fit full page; >1× = zoomed for precise taps on small UI)
    @State private var zoomScale: CGFloat = 1
    @State private var baseZoomScale: CGFloat = 1
    @State private var panOffset: CGSize = .zero
    @State private var basePanOffset: CGSize = .zero
    @State private var tapRipple: CGPoint?

    @State private var scrollAccumulator = CGSize.zero
    @State private var lastScrollSend = Date.distantPast
    @State private var lastDragLocation: CGPoint?

    private var isRunning: Bool { status?.isRunning == true }

    var body: some View {
        GeometryReader { outer in
            let insets = outer.safeAreaInsets
            let totalW = outer.size.width
            let totalH = outer.size.height
            let fold = horizontalDivision(in: outer.size)
            let isPortraitDuo = fold != nil || (sizeClass == .regular && totalH > totalW)
            let showDeck = isPortraitDuo && deckEnabled && !urlFocused && !showingSystemInput
            let regularFullBleed = sizeClass == .regular
            // On open Duo, hide the status bar and pull the bar right up to the top bezel,
            // keeping clean clearance for the rounded corners and top-right camera cutout.
            let topPad: CGFloat = regularFullBleed ? 12 : (insets.top + 4)
            let leadingPad: CGFloat = regularFullBleed ? 14 : 8
            let trailingPad: CGFloat = regularFullBleed ? (insets.top >= 40 ? 64 : 14) : 10
            let headerHeight: CGFloat = topPad + 36
            let deckBottomPad = max(10, insets.bottom * 0.45)

            VStack(spacing: 0) {
                topBar(
                    laptopMode: isPortraitDuo,
                    deckShown: showDeck,
                    topPadding: topPad,
                    leadingPadding: leadingPad,
                    trailingPadding: trailingPad
                )
                .frame(height: headerHeight, alignment: .top)
                .background(Color(uiColor: .secondarySystemBackground))
                Divider()

                if showDeck {
                    let availableH = max(240, outer.size.height - headerHeight - 1)
                    let aspect = max(0.5, viewportSize.width / max(1, viewportSize.height))
                    let idealBrowserH = outer.size.width / aspect
                    let browserH: CGFloat = {
                        if let fold {
                            return max(160, fold.minY - headerHeight)
                        }
                        return min(max(availableH * 0.46, idealBrowserH), availableH * 0.56)
                    }()

                    viewportArea(alignTop: true)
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

                    laptopDeck(bottomPadding: deckBottomPad)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    viewportArea(alignTop: false)
                    if showingSystemInput || showingKeyboardBar {
                        Divider()
                        keyboardInputBar
                    }
                    if !isPortraitDuo {
                        Divider()
                        bottomBar
                            .padding(.bottom, insets.bottom)
                            .background(Color(uiColor: .secondarySystemBackground))
                    } else {
                        Color.clear.frame(height: insets.bottom)
                    }
                }
            }
            .background(Color(uiColor: .systemBackground))
        }
        .background { BrowserDivisionProbe(division: $division).allowsHitTesting(false) }
        .ignoresSafeArea(.container, edges: [.top, .bottom])
        .statusBarHidden(sizeClass == .regular)
        .sheet(isPresented: $showingTabs) {
            tabsSheet
                .presentationDetents([.medium, .large])
        }
        .task(id: scenePhase == .active) {
            guard scenePhase == .active else {
                await store.browserDetach()
                return
            }
            await runSessionLoop()
        }
        .onDisappear {
            Task { await store.browserDetach() }
        }
        .onChange(of: status?.currentURL ?? "") { _, next in
            if !urlFocused, !next.isEmpty { urlDraft = next }
        }
    }

    private func horizontalDivision(in size: CGSize) -> CGRect? {
        guard let division, division.width > division.height,
              division.minY > 120, division.maxY < size.height - 120 else { return nil }
        return division
    }

    // MARK: - Top Bar

    private func topBar(laptopMode: Bool, deckShown: Bool, topPadding: CGFloat, leadingPadding: CGFloat, trailingPadding: CGFloat) -> some View {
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
                    .foregroundStyle(.secondary)
                TextField("URL or search…", text: $urlDraft)
                    .font(.subheadline)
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
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(Color(uiColor: .secondarySystemFill), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .disabled(!isRunning)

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
                Button { showingTabs = true } label: {
                    ZStack {
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .strokeBorder(.primary, lineWidth: 1.5)
                            .frame(width: 20, height: 20)
                        Text("\(max(0, status?.tabs.count ?? 0))")
                            .font(.system(size: 10, weight: .bold).monospacedDigit())
                    }
                    .frame(width: 28, height: 30)
                }
                .disabled(!isRunning)
                .accessibilityLabel("Tabs")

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
                        .foregroundStyle(deckShown ? Color.accentColor : .primary)
                        .frame(width: 28, height: 30)
                }
                .accessibilityLabel(deckShown ? "Hide keyboard and trackpad" : "Show keyboard and trackpad")
            }
        }
        .padding(.leading, leadingPadding)
        .padding(.trailing, trailingPadding)
        .padding(.top, topPadding)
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

    // MARK: - Portrait Duo Laptop Deck (Full Keyboard + Trackpad)

    private func laptopDeck(bottomPadding: CGFloat) -> some View {
        GeometryReader { deckGeo in
            let stripH: CGFloat = 30
            let bodyH = max(190, deckGeo.size.height - stripH - bottomPadding - 8)
            let keyboardH = min(248, max(188, bodyH * 0.52))
            let trackpadW = min(deckGeo.size.width - 14, max(420, deckGeo.size.width * 0.88))

            VStack(spacing: 5) {
                deckUtilityBar
                    .frame(height: stripH)

                MultiTouchKeyboardView(
                    enabled: isRunning,
                    onKey: { event in handleDeckKey(event) }
                )
                .frame(maxWidth: .infinity)
                .frame(height: keyboardH)
                .padding(.horizontal, 6)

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
            .background(Color(white: 0.085))
        }
    }

    private var deckUtilityBar: some View {
        HStack(spacing: 6) {
            deckPill("Copy", icon: "doc.on.doc") { copyFromPage() }
            deckPill("Paste", icon: "doc.on.clipboard") { pasteToPage() }
            deckPill("Select All", icon: nil) {
                sendAction(.init(kind: "selectAll", tabID: status?.selectedTabID))
            }
            deckPill("Undo", icon: "arrow.uturn.backward") {
                sendAction(.init(kind: "key", tabID: status?.selectedTabID, key: "z", code: "KeyZ", vk: 90, modifiers: 4, commands: ["undo"]))
            }

            Spacer(minLength: 4)

            deckPill("AutoFill / Dictate", icon: "text.cursor") {
                showingSystemInput = true
                inputFocused = true
            }
        }
        .padding(.horizontal, 10)
        .padding(.top, 4)
        .disabled(!isRunning)
    }

    private func deckPill(_ title: String, icon: String?, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if let icon { Image(systemName: icon).font(.system(size: 11, weight: .medium)) }
                Text(title).font(.system(size: 11.5, weight: .medium))
            }
            .foregroundStyle(Color.white.opacity(0.88))
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(Color.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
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

    private var bottomBar: some View {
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
                    showingKeyboardBar ? Color.accentColor.opacity(0.2) : Color(uiColor: .tertiarySystemFill),
                    in: Capsule()
                )
                .foregroundStyle(showingKeyboardBar ? Color.accentColor : .primary)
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

            Button { showingTabs = true } label: {
                ZStack {
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .strokeBorder(.primary, lineWidth: 1.5)
                        .frame(width: 22, height: 22)
                    Text("\(max(0, status?.tabs.count ?? 0))")
                        .font(.system(size: 11, weight: .bold).monospacedDigit())
                }
                .frame(width: 38, height: 34)
            }
            .disabled(!isRunning)
            .accessibilityLabel("Tabs")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color(uiColor: .secondarySystemBackground))
    }

    // MARK: - Tabs Sheet

    private var tabsSheet: some View {
        NavigationStack {
            List {
                ForEach(status?.tabs ?? []) { tab in
                    let active = tab.id == status?.selectedTabID
                    Button {
                        showingTabs = false
                        frameSeq = 0
                        sendAction(.init(kind: "selectTab", tabID: tab.id))
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: active ? "checkmark.circle.fill" : "globe")
                                .foregroundStyle(active ? Color.accentColor : .secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(tab.displayTitle)
                                    .font(.subheadline.weight(active ? .semibold : .regular))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Text(tab.url)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                    }
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) {
                            sendAction(.init(kind: "closeTab", tabID: tab.id))
                        } label: {
                            Label("Close", systemImage: "xmark")
                        }
                    }
                }
            }
            .navigationTitle("Browser Tabs")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        showingTabs = false
                        frameSeq = 0
                        sendAction(.init(kind: "newTab", url: "about:blank"))
                    } label: {
                        Label("New Tab", systemImage: "plus")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { showingTabs = false }
                }
            }
        }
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
        await loadStatus()
        await withTaskGroup(of: Void.self) { group in
            // Frame long-poll stream
            group.addTask { @MainActor in
                while !Task.isCancelled {
                    guard self.isRunning else {
                        try? await Task.sleep(for: .milliseconds(500))
                        continue
                    }
                    do {
                        let result = try await store.browserFrame(after: frameSeq, tab: status?.selectedTabID)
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

    private func loadStatus() async {
        do {
            let next = try await store.browserStatus()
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

    private func startBrowser() {
        guard !starting else { return }
        starting = true
        errorMessage = nil
        Task {
            defer { starting = false }
            do {
                let next = try await store.browserStart()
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

// MARK: - Full Multi-Touch Mac Keyboard

private struct DeckKeyEvent {
    let key: String
    let code: String
    let vk: Int
    let text: String?
    let modifiers: Int
}

private enum DeckModifier: Hashable {
    case shift, control, option, command

    var cdpBit: Int {
        switch self {
        case .option: return 1
        case .control: return 2
        case .command: return 4
        case .shift: return 8
        }
    }
}

private struct DeckKeySpec {
    enum Kind {
        case char(normal: String, shifted: String, code: String, vk: Int, isLetter: Bool)
        case special(label: String, key: String, code: String, vk: Int, text: String?, repeatable: Bool, accent: Bool)
        case modifier(label: String, mod: DeckModifier)
        case caps
        case arrowStack // stacked Up / Down half-keys like a MacBook
    }
    let id: String
    let width: CGFloat
    let kind: Kind

    static func letter(_ lower: String, vk: Int) -> DeckKeySpec {
        let upper = lower.uppercased()
        return DeckKeySpec(id: "Key\(upper)", width: 1.0, kind: .char(normal: lower, shifted: upper, code: "Key\(upper)", vk: vk, isLetter: true))
    }

    static func symbol(_ normal: String, _ shifted: String, code: String, vk: Int, width: CGFloat = 1.0) -> DeckKeySpec {
        DeckKeySpec(id: code, width: width, kind: .char(normal: normal, shifted: shifted, code: code, vk: vk, isLetter: false))
    }
}

private struct MultiTouchKeyboardView: UIViewRepresentable {
    let enabled: Bool
    let onKey: (DeckKeyEvent) -> Void

    func makeUIView(context: Context) -> KeyboardSurfaceView {
        let view = KeyboardSurfaceView()
        view.onKey = onKey
        view.isUserInteractionEnabled = enabled
        view.alpha = enabled ? 1.0 : 0.45
        return view
    }

    func updateUIView(_ uiView: KeyboardSurfaceView, context: Context) {
        uiView.onKey = onKey
        uiView.isUserInteractionEnabled = enabled
        uiView.alpha = enabled ? 1.0 : 0.45
    }
}

private final class KeyboardSurfaceView: UIView {
    var onKey: (DeckKeyEvent) -> Void = { _ in }

    private struct PlacedKey {
        let keyID: String
        let rect: CGRect
        let spec: DeckKeySpec
        let subArrowUp: Bool? // non-nil only for stacked up/down arrow halves
    }

    private static let rows: [[DeckKeySpec]] = [
        [
            .symbol("`", "~", code: "Backquote", vk: 192),
            .symbol("1", "!", code: "Digit1", vk: 49),
            .symbol("2", "@", code: "Digit2", vk: 50),
            .symbol("3", "#", code: "Digit3", vk: 51),
            .symbol("4", "$", code: "Digit4", vk: 52),
            .symbol("5", "%", code: "Digit5", vk: 53),
            .symbol("6", "^", code: "Digit6", vk: 54),
            .symbol("7", "&", code: "Digit7", vk: 55),
            .symbol("8", "*", code: "Digit8", vk: 56),
            .symbol("9", "(", code: "Digit9", vk: 57),
            .symbol("0", ")", code: "Digit0", vk: 48),
            .symbol("-", "_", code: "Minus", vk: 189),
            .symbol("=", "+", code: "Equal", vk: 187),
            DeckKeySpec(id: "Backspace", width: 1.65, kind: .special(label: "⌫", key: "Backspace", code: "Backspace", vk: 8, text: nil, repeatable: true, accent: false)),
        ],
        [
            DeckKeySpec(id: "Tab", width: 1.5, kind: .special(label: "tab", key: "Tab", code: "Tab", vk: 9, text: nil, repeatable: false, accent: false)),
            .letter("q", vk: 81), .letter("w", vk: 87), .letter("e", vk: 69), .letter("r", vk: 82),
            .letter("t", vk: 84), .letter("y", vk: 89), .letter("u", vk: 85), .letter("i", vk: 73),
            .letter("o", vk: 79), .letter("p", vk: 80),
            .symbol("[", "{", code: "BracketLeft", vk: 219),
            .symbol("]", "}", code: "BracketRight", vk: 221),
            .symbol("\\", "|", code: "Backslash", vk: 220, width: 1.15),
        ],
        [
            DeckKeySpec(id: "CapsLock", width: 1.75, kind: .caps),
            .letter("a", vk: 65), .letter("s", vk: 83), .letter("d", vk: 68), .letter("f", vk: 70),
            .letter("g", vk: 71), .letter("h", vk: 72), .letter("j", vk: 74), .letter("k", vk: 75),
            .letter("l", vk: 76),
            .symbol(";", ":", code: "Semicolon", vk: 186),
            .symbol("'", "\"", code: "Quote", vk: 222),
            DeckKeySpec(id: "Enter", width: 1.9, kind: .special(label: "return", key: "Enter", code: "Enter", vk: 13, text: "\r", repeatable: false, accent: true)),
        ],
        [
            DeckKeySpec(id: "ShiftLeft", width: 2.3, kind: .modifier(label: "⇧", mod: .shift)),
            .letter("z", vk: 90), .letter("x", vk: 88), .letter("c", vk: 67), .letter("v", vk: 86),
            .letter("b", vk: 66), .letter("n", vk: 78), .letter("m", vk: 77),
            .symbol(",", "<", code: "Comma", vk: 188),
            .symbol(".", ">", code: "Period", vk: 190),
            .symbol("/", "?", code: "Slash", vk: 191),
            DeckKeySpec(id: "ShiftRight", width: 2.35, kind: .modifier(label: "⇧", mod: .shift)),
        ],
        [
            DeckKeySpec(id: "Escape", width: 1.2, kind: .special(label: "esc", key: "Escape", code: "Escape", vk: 27, text: nil, repeatable: false, accent: false)),
            DeckKeySpec(id: "ControlLeft", width: 1.1, kind: .modifier(label: "⌃", mod: .control)),
            DeckKeySpec(id: "AltLeft", width: 1.1, kind: .modifier(label: "⌥", mod: .option)),
            DeckKeySpec(id: "MetaLeft", width: 1.35, kind: .modifier(label: "⌘", mod: .command)),
            DeckKeySpec(id: "Space", width: 5.55, kind: .special(label: "", key: " ", code: "Space", vk: 32, text: " ", repeatable: true, accent: false)),
            DeckKeySpec(id: "MetaRight", width: 1.25, kind: .modifier(label: "⌘", mod: .command)),
            DeckKeySpec(id: "ArrowLeft", width: 1.05, kind: .special(label: "◀", key: "ArrowLeft", code: "ArrowLeft", vk: 37, text: nil, repeatable: true, accent: false)),
            DeckKeySpec(id: "ArrowStack", width: 1.05, kind: .arrowStack),
            DeckKeySpec(id: "ArrowRight", width: 1.05, kind: .special(label: "▶", key: "ArrowRight", code: "ArrowRight", vk: 39, text: nil, repeatable: true, accent: false)),
        ],
    ]

    private var placed: [PlacedKey] = []
    private var activeTouches: [UITouch: String] = [:]
    private var heldModifiers: Set<DeckModifier> = []
    private var stickyModifiers: Set<DeckModifier> = []
    private var capsLock = false
    private var modifierUsedWhileHeld: Set<DeckModifier> = []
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

    private var isShiftActive: Bool {
        heldModifiers.contains(.shift) || stickyModifiers.contains(.shift)
    }

    private func isModActive(_ mod: DeckModifier) -> Bool {
        heldModifiers.contains(mod) || stickyModifiers.contains(mod)
    }

    private func currentModifierMask() -> Int {
        var mask = 0
        for mod in heldModifiers.union(stickyModifiers) {
            mask |= mod.cdpBit
        }
        return mask
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        rebuildLayout()
        setNeedsDisplay()
    }

    private func rebuildLayout() {
        placed.removeAll()
        let gapX: CGFloat = 5
        let gapY: CGFloat = 5
        let rowCount = CGFloat(Self.rows.count)
        let rowH = max(24, (bounds.height - gapY * (rowCount - 1)) / rowCount)

        for (rIdx, row) in Self.rows.enumerated() {
            let totalWeight = row.reduce(CGFloat(0)) { $0 + $1.width }
            let usableW = max(1, bounds.width - gapX * CGFloat(row.count - 1))
            let unitW = usableW / totalWeight
            let y = CGFloat(rIdx) * (rowH + gapY)
            var x: CGFloat = 0

            for spec in row {
                let w = spec.width * unitW
                if case .arrowStack = spec.kind {
                    let halfGap: CGFloat = 3
                    let halfH = (rowH - halfGap) / 2
                    placed.append(PlacedKey(keyID: "ArrowUp", rect: CGRect(x: x, y: y, width: w, height: halfH), spec: spec, subArrowUp: true))
                    placed.append(PlacedKey(keyID: "ArrowDown", rect: CGRect(x: x, y: y + halfH + halfGap, width: w, height: halfH), spec: spec, subArrowUp: false))
                } else {
                    placed.append(PlacedKey(keyID: spec.id, rect: CGRect(x: x, y: y, width: w, height: rowH), spec: spec, subArrowUp: nil))
                }
                x += w + gapX
            }
        }
    }

    override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext() else { return }
        let pressedIDs = Set(activeTouches.values)

        for item in placed {
            let pressed = pressedIDs.contains(item.keyID)
            let radius: CGFloat = item.subArrowUp != nil ? 5 : 7
            let path = UIBezierPath(roundedRect: item.rect, cornerRadius: radius)

            let fillColor: UIColor
            let textColor: UIColor
            switch item.spec.kind {
            case .char:
                fillColor = pressed ? UIColor(white: 0.34, alpha: 1) : UIColor(white: 0.18, alpha: 1)
                textColor = .white
            case .special(_, _, _, _, _, _, let accent):
                if accent {
                    fillColor = pressed ? UIColor.systemBlue.withAlphaComponent(0.75) : UIColor.systemBlue
                    textColor = .white
                } else if item.keyID == "Space" {
                    fillColor = pressed ? UIColor(white: 0.32, alpha: 1) : UIColor(white: 0.18, alpha: 1)
                    textColor = .white
                } else {
                    fillColor = pressed ? UIColor(white: 0.30, alpha: 1) : UIColor(white: 0.135, alpha: 1)
                    textColor = UIColor(white: 0.88, alpha: 1)
                }
            case .modifier(_, let mod):
                let lit = pressed || isModActive(mod)
                fillColor = lit ? UIColor.systemBlue.withAlphaComponent(0.82) : UIColor(white: 0.135, alpha: 1)
                textColor = lit ? .white : UIColor(white: 0.88, alpha: 1)
            case .caps:
                let lit = pressed || capsLock
                fillColor = lit ? UIColor(white: 0.25, alpha: 1) : UIColor(white: 0.135, alpha: 1)
                textColor = lit ? .white : UIColor(white: 0.88, alpha: 1)
            case .arrowStack:
                fillColor = pressed ? UIColor(white: 0.30, alpha: 1) : UIColor(white: 0.135, alpha: 1)
                textColor = UIColor(white: 0.88, alpha: 1)
            }

            ctx.saveGState()
            fillColor.setFill()
            path.fill()

            // Crisp hairline keycap edge
            UIColor.white.withAlphaComponent(pressed ? 0.22 : 0.08).setStroke()
            path.lineWidth = 0.75
            path.stroke()

            // Draw legend
            switch item.spec.kind {
            case .char(let normal, let shifted, _, _, let isLetter):
                if isLetter {
                    let display = (isShiftActive != capsLock) ? shifted : normal
                    drawCentered(display, in: item.rect, font: .systemFont(ofSize: 16, weight: .medium), color: textColor)
                } else {
                    let shiftOn = isShiftActive
                    let main = shiftOn ? shifted : normal
                    let alt = shiftOn ? normal : shifted
                    let altRect = CGRect(x: item.rect.minX + 4, y: item.rect.minY + 2, width: item.rect.width - 8, height: 12)
                    drawText(alt, in: altRect, font: .systemFont(ofSize: 9.5, weight: .regular), color: UIColor.white.withAlphaComponent(0.42), alignment: .left)
                    let mainRect = CGRect(x: item.rect.minX, y: item.rect.minY + 6, width: item.rect.width, height: item.rect.height - 6)
                    drawCentered(main, in: mainRect, font: .systemFont(ofSize: 15, weight: .medium), color: textColor)
                }

            case .special(let label, _, _, _, _, _, _):
                let size: CGFloat = label.count > 2 ? 12.5 : (label == "◀" || label == "▶" ? 10 : 15)
                drawCentered(label, in: item.rect, font: .systemFont(ofSize: size, weight: .medium), color: textColor)

            case .modifier(let label, _):
                drawCentered(label, in: item.rect, font: .systemFont(ofSize: 15, weight: .medium), color: textColor)

            case .caps:
                let dotRect = CGRect(x: item.rect.minX + 6, y: item.rect.minY + 6, width: 5, height: 5)
                (capsLock ? UIColor.systemGreen : UIColor.white.withAlphaComponent(0.20)).setFill()
                UIBezierPath(ovalIn: dotRect).fill()
                drawCentered("caps", in: item.rect, font: .systemFont(ofSize: 12, weight: .medium), color: textColor)

            case .arrowStack:
                let symbol = (item.subArrowUp == true) ? "▲" : "▼"
                drawCentered(symbol, in: item.rect, font: .systemFont(ofSize: 9, weight: .semibold), color: textColor)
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

    private func drawText(_ string: String, in rect: CGRect, font: UIFont, color: UIColor, alignment: NSTextAlignment) {
        let para = NSMutableParagraphStyle()
        para.alignment = alignment
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color, .paragraphStyle: para]
        (string as NSString).draw(in: rect, withAttributes: attrs)
    }

    private func key(at point: CGPoint) -> PlacedKey? {
        if let exact = placed.first(where: { $0.rect.contains(point) }) { return exact }
        // Nearest key within 6pt forgiving hit margin (gaps between keys)
        var best: (PlacedKey, CGFloat)?
        for item in placed {
            let expanded = item.rect.insetBy(dx: -4, dy: -4)
            guard expanded.contains(point) else { continue }
            let d = hypot(point.x - item.rect.midX, point.y - item.rect.midY)
            if best == nil || d < best!.1 { best = (item, d) }
        }
        return best?.0
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            guard let item = key(at: touch.location(in: self)) else { continue }
            activeTouches[touch] = item.keyID
            haptic.impactOccurred(intensity: 0.65)
            haptic.prepare()

            switch item.spec.kind {
            case .modifier(_, let mod):
                heldModifiers.insert(mod)
                modifierUsedWhileHeld.remove(mod)
            case .caps:
                capsLock.toggle()
            case .char, .special, .arrowStack:
                modifierUsedWhileHeld.formUnion(heldModifiers)
                fire(item)
                if isRepeatable(item) {
                    startAutoRepeat(for: item)
                }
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
            guard let item = placed.first(where: { $0.keyID == keyID }) else { continue }
            if case .modifier(_, let mod) = item.spec.kind {
                // Only remove from held if no other active touch holds the same modifier (e.g. Left + Right Shift)
                let stillHeld = activeTouches.values.contains { id in
                    if let other = placed.first(where: { $0.keyID == id }),
                       case .modifier(_, let otherMod) = other.spec.kind {
                        return otherMod == mod
                    }
                    return false
                }
                if !stillHeld {
                    heldModifiers.remove(mod)
                    if !cancelled && !modifierUsedWhileHeld.contains(mod) {
                        // Single tap toggles sticky one-shot modifier; quick double-tap Shift toggles Caps Lock.
                        let now = Date()
                        if mod == .shift, now.timeIntervalSince(lastShiftTapAt) < 0.32 {
                            capsLock.toggle()
                            stickyModifiers.remove(.shift)
                            lastShiftTapAt = .distantPast
                        } else {
                            if stickyModifiers.contains(mod) {
                                stickyModifiers.remove(mod)
                            } else {
                                stickyModifiers.insert(mod)
                            }
                            if mod == .shift { lastShiftTapAt = now }
                        }
                    }
                    modifierUsedWhileHeld.remove(mod)
                }
            }
        }
        setNeedsDisplay()
    }

    private func isRepeatable(_ item: PlacedKey) -> Bool {
        switch item.spec.kind {
        case .special(_, _, _, _, _, let repeatable, _): return repeatable
        case .arrowStack: return true
        default: return false
        }
    }

    private func startAutoRepeat(for item: PlacedKey) {
        stopAutoRepeat()
        repeatingKeyID = item.keyID
        repeatDelayTimer = Timer.scheduledTimer(withTimeInterval: 0.36, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.repeatingKeyID == item.keyID else { return }
                self.repeatTimer = Timer.scheduledTimer(withTimeInterval: 0.06, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self, self.repeatingKeyID == item.keyID else { return }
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
        let mods = currentModifierMask()
        switch item.spec.kind {
        case .char(let normal, let shifted, let code, let vk, let isLetter):
            let useUpper = isLetter ? (isShiftActive != capsLock) : isShiftActive
            let ch = useUpper ? shifted : normal
            onKey(DeckKeyEvent(key: ch, code: code, vk: vk, text: ch, modifiers: mods))

        case .special(_, let key, let code, let vk, let text, _, _):
            onKey(DeckKeyEvent(key: key, code: code, vk: vk, text: text, modifiers: mods))

        case .arrowStack:
            let up = item.subArrowUp == true
            onKey(DeckKeyEvent(key: up ? "ArrowUp" : "ArrowDown", code: up ? "ArrowUp" : "ArrowDown", vk: up ? 38 : 40, text: nil, modifiers: mods))

        case .modifier, .caps:
            break
        }

        // Clear one-shot sticky modifiers after firing a non-modifier key.
        if !stickyModifiers.isEmpty {
            stickyModifiers.removeAll()
            setNeedsDisplay()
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

    private let clickBarHeight: CGFloat = 36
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
