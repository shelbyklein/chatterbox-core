import AppKit
import Carbon.HIToolbox
import SwiftUI

/// Embedded interactive viewer for Chatterbox's persistent headless `agent-browser` (Chrome CDP).
///
/// Opens on demand inside the center pane (with `FloatingChat` available in the bottom-right corner)
/// so you can watch agents browse, solve CAPTCHAs/SSO/2FA, or inspect pages without ever popping a
/// desktop Chrome window. Closing the view immediately stops screencasting and closes the WebSocket.
struct AgentBrowserView: View {
    @State private var client = AgentBrowserClient.shared
    @State private var urlDraft = ""
    @FocusState private var urlFocused: Bool
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            tabStrip
            Divider()
            navigationBar
            Divider()
            viewportArea
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear {
            urlDraft = client.currentURL
            client.attach()
        }
        .onDisappear {
            client.detach()
        }
        .onChange(of: client.currentURL) { old, next in
            if !urlFocused || (old.isEmpty && urlDraft.isEmpty) { urlDraft = next }
        }
    }

    // MARK: - Tab Strip

    private var tabStrip: some View {
        HStack(spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(client.tabs) { tab in
                        let active = tab.id == client.selectedTabID
                        AgentBrowserTabChip(
                            title: tab.displayTitle,
                            active: active,
                            onSelect: { client.selectTab(tab) },
                            onClose: { client.closeTab(tab) }
                        )
                    }
                    if client.isRunning {
                        Button { client.newTab() } label: {
                            Image(systemName: "plus")
                                .font(.system(size: 11, weight: .semibold))
                                .frame(width: 24, height: 24)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                        .help("New tab (⌘T)")
                    }
                }
                .padding(.vertical, 4)
            }

            Spacer(minLength: 8)

            HStack(spacing: 6) {
                statusPill
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Close Browser (⌥⌘B)")
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 34)
        .background(.bar)
    }

    private var statusPill: some View {
        let running = client.isRunning
        let visible = client.browserMode == "visible"
        return HStack(spacing: 5) {
            Circle()
                .fill(running ? (visible ? Color.orange : Color.green) : Color.secondary.opacity(0.45))
                .frame(width: 6, height: 6)
            Text(client.busyAction ?? (running ? (visible ? "Chrome Window" : "Headless") : "Stopped"))
                .font(.caption2.weight(.medium))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(Color.primary.opacity(0.06), in: Capsule())
    }

    // MARK: - Navigation Bar

    private var navigationBar: some View {
        HStack(spacing: 6) {
            Button { client.goBack() } label: { Image(systemName: "chevron.left") }
                .disabled(!client.canGoBack || client.state != .connected)
                .help("Back")
            Button { client.goForward() } label: { Image(systemName: "chevron.right") }
                .disabled(!client.canGoForward || client.state != .connected)
                .help("Forward")
            Button { client.reload() } label: { Image(systemName: "arrow.clockwise") }
                .disabled(client.state != .connected)
                .help("Reload (⌘R)")

            HStack(spacing: 6) {
                Image(systemName: client.currentURL.hasPrefix("https://") ? "lock.fill" : "globe")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                TextField("Enter URL or search…", text: $urlDraft)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .focused($urlFocused)
                    .onSubmit {
                        urlFocused = false
                        client.navigate(to: urlDraft)
                    }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(urlFocused ? Color.accentColor.opacity(0.7) : Color.primary.opacity(0.1), lineWidth: 1)
            )
            .disabled(!client.isRunning)

            Menu {
                if client.savedSites.isEmpty {
                    Text("No saved sites yet")
                } else {
                    ForEach(client.savedSites) { site in
                        Button(site.name) { client.openSavedSite(site) }
                    }
                    Divider()
                    Menu("Open in New Tab") {
                        ForEach(client.savedSites) { site in
                            Button(site.name) { client.openSavedSite(site, newTab: true) }
                        }
                    }
                }
            } label: {
                Image(systemName: "bookmark")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .disabled(!client.isRunning)
            .help("Saved Sites (sites.json)")

            Button { client.fitWindow.toggle() } label: {
                Image(systemName: client.fitWindow ? "rectangle.arrowtriangle.2.inward" : "aspectratio")
                    .foregroundStyle(client.fitWindow ? Color.accentColor : .primary)
            }
            .disabled(!client.isRunning)
            .help(client.fitWindow
                  ? "Fit-Window active — click to restore 1440×960 default viewport"
                  : "Viewport locked to 1440×960 so agent layouts stay steady — click to fit window")

            Button { client.revealDownloads() } label: {
                Image(systemName: "arrow.down.circle")
            }
            .help("Show Agent Browser Downloads in Finder")

            if client.browserMode == "visible" {
                Button { client.switchBackToHeadless() } label: {
                    Image(systemName: "eye.slash")
                }
                .disabled(client.busyAction != nil)
                .help("Switch persistent Chrome back to headless mode")
            } else {
                Button { client.popOutVisible() } label: {
                    Image(systemName: "macwindow.badge.plus")
                }
                .disabled(client.busyAction != nil)
                .help("Pop out visible Chrome window (escape hatch for Touch ID passkeys)")
            }
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.bar)
    }

    // MARK: - Viewport

    @ViewBuilder
    private var viewportArea: some View {
        ZStack {
            Color(nsColor: NSColor(white: 0.08, alpha: 1))

            switch client.state {
            case .stopped:
                ContentUnavailableView {
                    Label("Agent Browser is Stopped", systemImage: "globe")
                } description: {
                    Text("Start the isolated headless Chrome session shared by your agents. Your personal Chrome and logins are never touched.")
                } actions: {
                    Button("Start Browser") { client.startBrowser() }
                        .buttonStyle(.borderedProminent)
                        .disabled(client.busyAction != nil)
                }

            case .starting:
                VStack(spacing: 12) {
                    ProgressView()
                    Text(client.busyAction ?? "Starting headless Chrome…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }

            case .error(let message):
                ContentUnavailableView {
                    Label("Couldn't Connect to Agent Browser", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(message)
                } actions: {
                    HStack(spacing: 10) {
                        Button("Retry") { Task { await client.refreshTabs(autoConnect: true) } }
                            .buttonStyle(.bordered)
                        Button("Start Browser") { client.startBrowser() }
                            .buttonStyle(.borderedProminent)
                    }
                }

            case .connecting, .connected:
                if client.tabs.isEmpty && client.state == .connected {
                    ContentUnavailableView {
                        Label("No Open Tabs", systemImage: "rectangle.stack")
                    } actions: {
                        Button("New Tab") { client.newTab() }
                            .buttonStyle(.borderedProminent)
                    }
                } else {
                    AgentBrowserCanvasView(
                        client: client,
                        frame: client.currentFrame,
                        viewportSize: CGSize(width: client.viewportWidth, height: client.viewportHeight),
                        onFocusAddressBar: { urlFocused = true }
                    )
                    .clipped()
                    if client.currentFrame == nil {
                        VStack(spacing: 10) {
                            ProgressView()
                            Text("Connecting to Chrome…")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(16)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10))
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
    }
}

private struct AgentBrowserTabChip: View {
    let title: String
    let active: Bool
    let onSelect: () -> Void
    let onClose: () -> Void
    @State private var hovered = false

    var body: some View {
        HStack(spacing: 6) {
            Text(title)
                .font(.system(size: 11.5, weight: active ? .semibold : .regular))
                .foregroundStyle(active ? .primary : .secondary)
                .lineLimit(1)
                .frame(maxWidth: 160, alignment: .leading)
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 14, height: 14)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .opacity(hovered || active ? 1 : 0)
            .help("Close tab")
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(active ? Color.primary.opacity(0.14) : hovered ? Color.primary.opacity(0.07) : Color.clear)
        )
        .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        .onTapGesture(perform: onSelect)
        .onHover { hovered = $0 }
    }
}

// MARK: - Interactive AppKit CDP Canvas

private struct AgentBrowserCanvasView: NSViewRepresentable {
    let client: AgentBrowserClient
    let frame: NSImage?
    let viewportSize: CGSize
    let onFocusAddressBar: () -> Void

    func makeNSView(context: Context) -> AgentBrowserNSView {
        let view = AgentBrowserNSView()
        view.client = client
        view.onFocusAddressBar = onFocusAddressBar
        return view
    }

    func updateNSView(_ nsView: AgentBrowserNSView, context: Context) {
        nsView.client = client
        nsView.onFocusAddressBar = onFocusAddressBar
        nsView.viewportSize = viewportSize
        if nsView.frameImage !== frame {
            nsView.frameImage = frame
            nsView.needsDisplay = true
        }
    }
}

private final class AgentBrowserNSView: NSView {
    weak var client: AgentBrowserClient?
    var onFocusAddressBar: (() -> Void)?
    var frameImage: NSImage?
    var viewportSize: CGSize = CGSize(width: 1440, height: 960)
    private var tracking: NSTrackingArea?
    private var pressedButtonsMask = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        clipsToBounds = true
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        wantsLayer = true
        clipsToBounds = true
    }

    override var acceptsFirstResponder: Bool { true }
    override var isOpaque: Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        tracking = area
    }

    override func layout() {
        super.layout()
        let size = bounds.size
        Task { @MainActor [weak client] in
            client?.updateFitContainerSize(size)
        }
    }

    private func renderedRect() -> NSRect {
        let imgSize = frameImage?.size ?? viewportSize
        guard imgSize.width > 0, imgSize.height > 0, bounds.width > 0, bounds.height > 0 else { return bounds }
        let scale = min(bounds.width / imgSize.width, bounds.height / imgSize.height)
        let w = imgSize.width * scale
        let h = imgSize.height * scale
        return NSRect(x: (bounds.width - w) / 2, y: (bounds.height - h) / 2, width: w, height: h)
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor(white: 0.08, alpha: 1).setFill()
        bounds.fill()
        guard let image = frameImage else { return }
        let dest = renderedRect()
        NSGraphicsContext.current?.imageInterpolation = .high
        image.draw(in: dest, from: .zero, operation: .sourceOver, fraction: 1)
    }

    private func cdpPoint(for event: NSEvent) -> (Double, Double)? {
        let local = convert(event.locationInWindow, from: nil)
        let dest = renderedRect()
        guard dest.width > 0, dest.height > 0 else { return nil }
        let nx = (local.x - dest.minX) / dest.width
        // AppKit Y is bottom-up; CDP Y is top-down.
        let ny = 1.0 - ((local.y - dest.minY) / dest.height)
        guard nx >= 0, nx <= 1, ny >= 0, ny <= 1 else { return nil }
        let x = Double(nx * viewportSize.width)
        let y = Double(ny * viewportSize.height)
        return (x, y)
    }

    private func cdpModifiers(_ flags: NSEvent.ModifierFlags) -> Int {
        var m = 0
        if flags.contains(.option) { m |= 1 }
        if flags.contains(.control) { m |= 2 }
        if flags.contains(.command) { m |= 4 }
        if flags.contains(.shift) { m |= 8 }
        return m
    }

    // MARK: Mouse & Scroll

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        pressedButtonsMask |= 1
        guard let (x, y) = cdpPoint(for: event) else { return }
        client?.dispatchMouse(type: "mousePressed", x: x, y: y, button: "left", buttons: pressedButtonsMask, clickCount: max(1, event.clickCount), modifiers: cdpModifiers(event.modifierFlags))
    }

    override func mouseUp(with event: NSEvent) {
        pressedButtonsMask &= ~1
        guard let (x, y) = cdpPoint(for: event) else { return }
        client?.dispatchMouse(type: "mouseReleased", x: x, y: y, button: "left", buttons: pressedButtonsMask, clickCount: max(1, event.clickCount), modifiers: cdpModifiers(event.modifierFlags))
    }

    override func mouseDragged(with event: NSEvent) {
        guard let (x, y) = cdpPoint(for: event) else { return }
        client?.dispatchMouse(type: "mouseMoved", x: x, y: y, button: "left", buttons: pressedButtonsMask, modifiers: cdpModifiers(event.modifierFlags))
    }

    override func rightMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        pressedButtonsMask |= 2
        guard let (x, y) = cdpPoint(for: event) else { return }
        client?.dispatchMouse(type: "mousePressed", x: x, y: y, button: "right", buttons: pressedButtonsMask, clickCount: max(1, event.clickCount), modifiers: cdpModifiers(event.modifierFlags))
    }

    override func rightMouseUp(with event: NSEvent) {
        pressedButtonsMask &= ~2
        guard let (x, y) = cdpPoint(for: event) else { return }
        client?.dispatchMouse(type: "mouseReleased", x: x, y: y, button: "right", buttons: pressedButtonsMask, clickCount: max(1, event.clickCount), modifiers: cdpModifiers(event.modifierFlags))
    }

    override func rightMouseDragged(with event: NSEvent) {
        guard let (x, y) = cdpPoint(for: event) else { return }
        client?.dispatchMouse(type: "mouseMoved", x: x, y: y, button: "right", buttons: pressedButtonsMask, modifiers: cdpModifiers(event.modifierFlags))
    }

    override func otherMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        pressedButtonsMask |= 4
        guard let (x, y) = cdpPoint(for: event) else { return }
        client?.dispatchMouse(type: "mousePressed", x: x, y: y, button: "middle", buttons: pressedButtonsMask, clickCount: max(1, event.clickCount), modifiers: cdpModifiers(event.modifierFlags))
    }

    override func otherMouseUp(with event: NSEvent) {
        pressedButtonsMask &= ~4
        guard let (x, y) = cdpPoint(for: event) else { return }
        client?.dispatchMouse(type: "mouseReleased", x: x, y: y, button: "middle", buttons: pressedButtonsMask, clickCount: max(1, event.clickCount), modifiers: cdpModifiers(event.modifierFlags))
    }

    override func mouseMoved(with event: NSEvent) {
        guard let (x, y) = cdpPoint(for: event) else { return }
        client?.dispatchMouse(type: "mouseMoved", x: x, y: y, button: "none", buttons: pressedButtonsMask, modifiers: cdpModifiers(event.modifierFlags))
    }

    override func scrollWheel(with event: NSEvent) {
        guard let (x, y) = cdpPoint(for: event) else { return }
        let scale: Double = event.hasPreciseScrollingDeltas ? 1.0 : 28.0
        let dx = -Double(event.scrollingDeltaX) * scale
        let dy = -Double(event.scrollingDeltaY) * scale
        guard dx != 0 || dy != 0 else { return }
        client?.dispatchWheel(x: x, y: y, deltaX: dx, deltaY: dy, modifiers: cdpModifiers(event.modifierFlags))
    }

    // MARK: Keyboard & Shortcuts

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self else { return super.performKeyEquivalent(with: event) }
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if mods == .command {
            switch key {
            case "v":
                if let text = NSPasteboard.general.string(forType: .string) {
                    client?.insertText(text)
                }
                return true
            case "c":
                client?.copySelectionToPasteboard()
                return true
            case "x":
                client?.copySelectionToPasteboard()
                client?.dispatchKey(type: "rawKeyDown", key: "Backspace", code: "Backspace", windowsVirtualKeyCode: 8)
                client?.dispatchKey(type: "keyUp", key: "Backspace", code: "Backspace", windowsVirtualKeyCode: 8)
                return true
            case "a":
                client?.selectAllInPage()
                return true
            case "z":
                client?.undoInPage(redo: false)
                return true
            case "r":
                client?.reload()
                return true
            case "l":
                onFocusAddressBar?()
                return true
            case "t":
                client?.newTab()
                return true
            case "w":
                if let id = client?.selectedTabID, let tab = client?.tabs.first(where: { $0.id == id }) {
                    client?.closeTab(tab)
                }
                return true
            default:
                break
            }
        } else if mods == [.command, .shift], key == "z" {
            client?.undoInPage(redo: true)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        let mods = cdpModifiers(event.modifierFlags)
        let mapped = mapKey(event)
        if let text = mapped.text, !text.isEmpty, mods & (2 | 4) == 0 {
            if mapped.isPrintableASCII {
                client?.dispatchKey(type: "keyDown", key: mapped.key, code: mapped.code, windowsVirtualKeyCode: mapped.vk, text: text, modifiers: mods)
            } else {
                client?.insertText(text)
            }
        } else {
            client?.dispatchKey(type: "rawKeyDown", key: mapped.key, code: mapped.code, windowsVirtualKeyCode: mapped.vk, text: mapped.key == "Enter" ? "\r" : nil, modifiers: mods)
            if mapped.key == "Enter", mods == 0 {
                client?.dispatchKey(type: "char", key: "Enter", code: mapped.code, windowsVirtualKeyCode: 13, text: "\r", modifiers: 0)
            }
        }
    }

    override func keyUp(with event: NSEvent) {
        let mods = cdpModifiers(event.modifierFlags)
        let mapped = mapKey(event)
        client?.dispatchKey(type: "keyUp", key: mapped.key, code: mapped.code, windowsVirtualKeyCode: mapped.vk, modifiers: mods)
    }

    private struct MappedKey {
        let key: String
        let code: String
        let vk: Int
        let text: String?
        let isPrintableASCII: Bool
    }

    private func mapKey(_ event: NSEvent) -> MappedKey {
        switch Int(event.keyCode) {
        case kVK_Return, kVK_ANSI_KeypadEnter: return MappedKey(key: "Enter", code: "Enter", vk: 13, text: nil, isPrintableASCII: false)
        case kVK_Tab: return MappedKey(key: "Tab", code: "Tab", vk: 9, text: nil, isPrintableASCII: false)
        case kVK_Delete: return MappedKey(key: "Backspace", code: "Backspace", vk: 8, text: nil, isPrintableASCII: false)
        case kVK_ForwardDelete: return MappedKey(key: "Delete", code: "Delete", vk: 46, text: nil, isPrintableASCII: false)
        case kVK_Escape: return MappedKey(key: "Escape", code: "Escape", vk: 27, text: nil, isPrintableASCII: false)
        case kVK_LeftArrow: return MappedKey(key: "ArrowLeft", code: "ArrowLeft", vk: 37, text: nil, isPrintableASCII: false)
        case kVK_RightArrow: return MappedKey(key: "ArrowRight", code: "ArrowRight", vk: 39, text: nil, isPrintableASCII: false)
        case kVK_UpArrow: return MappedKey(key: "ArrowUp", code: "ArrowUp", vk: 38, text: nil, isPrintableASCII: false)
        case kVK_DownArrow: return MappedKey(key: "ArrowDown", code: "ArrowDown", vk: 40, text: nil, isPrintableASCII: false)
        case kVK_Home: return MappedKey(key: "Home", code: "Home", vk: 36, text: nil, isPrintableASCII: false)
        case kVK_End: return MappedKey(key: "End", code: "End", vk: 35, text: nil, isPrintableASCII: false)
        case kVK_PageUp: return MappedKey(key: "PageUp", code: "PageUp", vk: 33, text: nil, isPrintableASCII: false)
        case kVK_PageDown: return MappedKey(key: "PageDown", code: "PageDown", vk: 34, text: nil, isPrintableASCII: false)
        case kVK_Space: return MappedKey(key: " ", code: "Space", vk: 32, text: " ", isPrintableASCII: true)
        default:
            let chars = event.characters ?? ""
            let base = event.charactersIgnoringModifiers ?? chars
            let scalar = chars.unicodeScalars.first
            let isPrintable = scalar.map { $0.value >= 32 && $0.value != 127 } ?? false
            let isASCII = scalar.map { $0.value >= 32 && $0.value < 127 } ?? false
            let vk: Int = {
                if let u = base.uppercased().unicodeScalars.first {
                    if u.value >= 65 && u.value <= 90 { return Int(u.value) }
                    if u.value >= 48 && u.value <= 57 { return Int(u.value) }
                }
                return 0
            }()
            let code: String = {
                if let u = base.uppercased().unicodeScalars.first {
                    if u.value >= 65 && u.value <= 90 { return "Key\(Character(u))" }
                    if u.value >= 48 && u.value <= 57 { return "Digit\(Character(u))" }
                }
                return ""
            }()
            return MappedKey(key: chars.isEmpty ? "Unidentified" : chars, code: code, vk: vk, text: isPrintable ? chars : nil, isPrintableASCII: isASCII)
        }
    }
}
