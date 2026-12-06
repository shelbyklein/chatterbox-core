import SwiftUI
import UIKit

/// Remote interactive viewer for the Mac's persistent headless `agent-browser`, proxied securely
/// through `chatterboxd` over home Wi-Fi or Tailscale using the phone's paired token.
///
/// Streams JPEG frames on demand only while open (long-poll with zero bytes on static pages) and
/// detaches immediately on dismiss so the Mac stops screencasting with zero idle overhead.
struct MobileAgentBrowserView: View {
    @Environment(MobileStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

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
        VStack(spacing: 0) {
            topBar
            Divider()
            viewportArea
            if showingKeyboardBar {
                Divider()
                keyboardInputBar
            }
            Divider()
            bottomBar
        }
        .background(Color(uiColor: .systemBackground))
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

    // MARK: - Top Bar

    private var topBar: some View {
        HStack(spacing: 8) {
            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.body.weight(.semibold))
                    .frame(width: 32, height: 32)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Close Agent Browser")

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
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Color(uiColor: .secondarySystemFill), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .disabled(!isRunning)

            Button {
                sendAction(.init(kind: "reload", tabID: status?.selectedTabID))
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.body)
                    .frame(width: 32, height: 32)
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
                    .frame(width: 32, height: 32)
            }
            .disabled(!isRunning)
            .accessibilityLabel("Saved Sites")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color(uiColor: .secondarySystemBackground))
    }

    // MARK: - Viewport

    private var viewportArea: some View {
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
                    let fitted = aspectFitRect(imageSize: frameImage?.size ?? viewportSize, in: geo.size)
                    ZStack {
                        if let image = frameImage {
                            Image(uiImage: image)
                                .resizable()
                                .interpolation(.high)
                                .frame(width: fitted.width, height: fitted.height)
                                .scaleEffect(zoomScale)
                                .offset(panOffset)
                                .position(x: geo.size.width / 2, y: geo.size.height / 2)
                        } else {
                            VStack(spacing: 10) {
                                ProgressView().tint(.white)
                                Text("Connecting to Mac browser…")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .position(x: geo.size.width / 2, y: geo.size.height / 2)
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
                                handleDragChanged(value, container: geo.size, fitted: fitted)
                            }
                            .onEnded { value in
                                handleDragEnded(value, container: geo.size, fitted: fitted)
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

    // MARK: - Keyboard & Quick Keys Bar

    private var keyboardInputBar: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                TextField("Type text to send to page…", text: $textInput)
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
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    quickKeyButton("Paste", icon: "doc.on.clipboard") {
                        if let clip = UIPasteboard.general.string, !clip.isEmpty {
                            sendAction(.init(kind: "insertText", tabID: status?.selectedTabID, text: clip))
                            showToast("Pasted to page")
                        } else {
                            showToast("Clipboard is empty")
                        }
                    }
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
                    quickKeyButton("Copy", icon: "doc.on.doc") {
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

    // MARK: - Bottom Bar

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

    // MARK: - Touch Coordinate Mapping

    private func aspectFitRect(imageSize: CGSize, in container: CGSize) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0, container.width > 0, container.height > 0 else {
            return CGRect(origin: .zero, size: container)
        }
        let scale = min(container.width / imageSize.width, container.height / imageSize.height)
        let w = imageSize.width * scale
        let h = imageSize.height * scale
        return CGRect(x: (container.width - w) / 2, y: (container.height - h) / 2, width: w, height: h)
    }

    private func cdpPoint(from location: CGPoint, container: CGSize, fitted: CGRect) -> CGPoint? {
        guard fitted.width > 0, fitted.height > 0 else { return nil }
        let cx = container.width / 2
        let cy = container.height / 2
        // Invert panOffset + zoomScale centered on the container center.
        let unpannedX = (location.x - panOffset.width - cx) / zoomScale + cx
        let unpannedY = (location.y - panOffset.height - cy) / zoomScale + cy
        let nx = (unpannedX - fitted.minX) / fitted.width
        let ny = (unpannedY - fitted.minY) / fitted.height
        guard nx >= 0, nx <= 1, ny >= 0, ny <= 1 else { return nil }
        return CGPoint(x: nx * viewportSize.width, y: ny * viewportSize.height)
    }

    private func handleDragChanged(_ value: DragGesture.Value, container: CGSize, fitted: CGRect) {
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
           let pt = cdpPoint(from: value.location, container: container, fitted: fitted) {
            let scaleX = viewportSize.width / max(1, fitted.width)
            let scaleY = viewportSize.height / max(1, fitted.height)
            let sendDX = -Double(scrollAccumulator.width * scaleX)
            let sendDY = -Double(scrollAccumulator.height * scaleY)
            scrollAccumulator = .zero
            lastScrollSend = now
            sendAction(.init(kind: "scroll", tabID: status?.selectedTabID, x: Double(pt.x), y: Double(pt.y), deltaX: sendDX, deltaY: sendDY))
        }
    }

    private func handleDragEnded(_ value: DragGesture.Value, container: CGSize, fitted: CGRect) {
        lastDragLocation = nil
        scrollAccumulator = .zero
        let distance = hypot(value.translation.width, value.translation.height)
        if zoomScale > 1.05, distance > 8 {
            basePanOffset = panOffset
            return
        }
        if distance <= 10, let pt = cdpPoint(from: value.location, container: container, fitted: fitted) {
            urlFocused = false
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
