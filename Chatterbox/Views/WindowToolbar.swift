import AppKit
import Observation
import SwiftUI

/// Mac Settings owns the choices. The companion service reads them for paired devices.
@MainActor @Observable
final class MacViewIcons {
    static let shared = MacViewIcons()
    private static let key = MacToolbarView.preferenceKey
    private let defaults: UserDefaults
    private var overrides: [String: String]

    init(defaults: UserDefaults = AppPreferences.defaults) {
        self.defaults = defaults
        let saved = defaults.dictionary(forKey: Self.key) as? [String: String] ?? [:]
        overrides = saved.filter { Self.available($0.value) }
    }

    static func available(_ symbol: String) -> Bool {
        !symbol.isEmpty && NSImage(systemSymbolName: symbol, accessibilityDescription: nil) != nil
    }

    func icon(for view: MacToolbarView) -> String { overrides[view.id] ?? view.defaultIcon }
    var isCustomized: Bool { !overrides.isEmpty }

    func set(_ symbol: String, for view: MacToolbarView) {
        guard Self.available(symbol), symbol != icon(for: view) else { return }
        overrides[view.id] = symbol == view.defaultIcon ? nil : symbol
        defaults.set(overrides, forKey: Self.key)
    }

    func reset() {
        overrides = [:]
        defaults.removeObject(forKey: Self.key)
    }
}

/// The main window's toolbar, owned by AppKit (#29).
///
/// SwiftUI rebuilds every item of a `.toolbar` — all of them, whichever view declares them —
/// whenever a view with a changed `.id` is replaced anywhere in the window. A chat switch does
/// exactly that, so each switch re-created and re-laid-out about a dozen toolbar items:
/// roughly 300 ms of main-thread work after every switch. Here the items are made once.
/// Plain buttons are native; the menus are SwiftUI, each in a hosting view kept for the
/// window's life that reads the open chat from `ChatToolbarBridge` and updates in place.
/// The window title and which items show are set from the same state.
@MainActor
final class WindowToolbar: NSObject, NSToolbarDelegate {
    private enum ID {
        static let studioHost = NSToolbarItem.Identifier("chatterbox.studioHost")
        static let sidebar = NSToolbarItem.Identifier("chatterbox.sidebar")
        static let home = NSToolbarItem.Identifier("chatterbox.home")
        static let studios = NSToolbarItem.Identifier("chatterbox.studios")
        static let settings = NSToolbarItem.Identifier("chatterbox.settings")
        static let newChat = NSToolbarItem.Identifier("chatterbox.newChat")
        /// The main views in one segmented group.
        static let views = NSToolbarItem.Identifier("chatterbox.views")
        /// The window's title, drawn as the first item: macOS leaves a stretchy gap after its own
        /// title, which pushed the view buttons toward the middle.
        static let title = NSToolbarItem.Identifier("chatterbox.title")
        static let pins = NSToolbarItem.Identifier("chatterbox.pins")
        static let remote = NSToolbarItem.Identifier("chatterbox.remote")
        static let images = NSToolbarItem.Identifier("chatterbox.images")
        static let usage = NSToolbarItem.Identifier("chatterbox.usage")
        static let terminal = NSToolbarItem.Identifier("chatterbox.terminal")
        /// Shows or hides the thread sidebar (ThreadSidebar.swift), at the far right.
        static let threadSidebar = NSToolbarItem.Identifier("chatterbox.threadSidebar")
        static let automations = NSToolbarItem.Identifier("chatterbox.automations")
        static let browser = NSToolbarItem.Identifier("chatterbox.browser")
        static let feedback = NSToolbarItem.Identifier("chatterbox.feedback")
        /// Home's Desk (DeskView.swift): what needs you, work to place, what's working.
        static let desk = NSToolbarItem.Identifier("chatterbox.desk")
        /// How hard the Mac is working (MacPressureViews.swift): a dot, "Mac busy" under pressure.
        static let pressure = NSToolbarItem.Identifier("chatterbox.pressure")
        /// The main views on the left, then the Desk; usage and the
        /// terminal; Settings, then New Chat (+) by itself at the far right. The thread sidebar
        /// toggle lives inside the session header.
        static let all: [NSToolbarItem.Identifier] = [title, views, desk, .flexibleSpace,
                                                       pressure, browser, automations, usage, terminal, feedback, .space, settings, .space, newChat]
        static let chat: [NSToolbarItem.Identifier] = [usage, images, terminal]
    }

    private let model: AppModel
    private let bridge: ChatToolbarBridge
    private let toolbar = NSToolbar(identifier: "chatterbox.main")
    private let titleLabel: NSTextField = {
        let label = NSTextField(labelWithString: Flavor.current.appName)
        label.font = .boldSystemFont(ofSize: NSFont.systemFontSize + 2)
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        // Reserve the same title space on every page so navigation never follows the
        // length of a session name or collapses toward the traffic lights on overview pages.
        label.widthAnchor.constraint(equalToConstant: 200).isActive = true
        return label
    }()
    private var items: [NSToolbarItem.Identifier: NSToolbarItem] = [:]
    private weak var window: NSWindow?

    #if DEBUG
    /// For tests: every toolbar made, and what each has attached.
    static var made: [WindowToolbar] = []
    static var reinstalls = 0
    var debugState: String { "session=\(bridge.session?.title ?? "nil") installed=\(window?.toolbar === toolbar)" }
    #endif

    init(model: AppModel, bridge: ChatToolbarBridge) {
        self.model = model
        self.bridge = bridge
        super.init()
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        #if DEBUG
        Self.made.append(self)
        #endif
    }

    /// Puts the toolbar on the window, once, and keeps it current from then on.
    func install(in window: NSWindow) {
        guard self.window !== window else { return }
        self.window = window
        window.toolbar = toolbar
        window.toolbarStyle = .unified
        // The title is the first toolbar item instead (it's still set, for the Window menu).
        window.titleVisibility = .hidden
        // Home's tabs are saved settings: switching them there moves the toolbar's highlight.
        pageObserver = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let page = AppPreferences.defaults.string(forKey: "macHomePage")
                let selection = AppPreferences.defaults.string(forKey: StudioSelection.key)
                if page != self.lastHomePage || selection != self.lastHomeSelection {
                    self.lastHomePage = page; self.lastHomeSelection = selection; self.apply()
                }
            }
        }
        applyTheme()
        // Some SwiftUI pages (Settings' tabs) put a toolbar of their own on the window, which
        // would drop this one; put it back.
        replaced = window.observe(\.toolbar, options: [.new]) { [weak self] window, _ in
            MainActor.assumeIsolated {
                guard let self, window.toolbar !== self.toolbar else { return }
                DispatchQueue.main.async { [weak self, weak window] in
                    guard let self, let window, window.toolbar !== self.toolbar else { return }
                    // Never a tug-of-war: if something keeps replacing it, stop for a moment
                    // (a page that wants its own toolbar) rather than freeze the window.
                    let now = Date()
                    self.recentReinstalls = self.recentReinstalls.filter { now.timeIntervalSince($0) < 2 } + [now]
                    guard self.recentReinstalls.count <= 3 else {
                        NSLog("Chatterbox: the window toolbar keeps being replaced; leaving it for now.")
                        return
                    }
                    #if DEBUG
                    Self.reinstalls += 1
                    #endif
                    window.toolbar = self.toolbar
                    self.apply()
                }
            }
        }
        track()
        if Flavor.current == .dev, !devDemoFired {
            devDemoFired = true
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(2))
                guard let self, self.window?.isVisible == true else { return }
                DeskModel.shared.triggerPreviewUpdate()
                try? await Task.sleep(for: .seconds(4))
                guard self.window?.isVisible == true else { return }
                DeskModel.shared.triggerPreviewUpdate()
            }
        }
    }
    private var replaced: NSKeyValueObservation?
    private var pageObserver: NSObjectProtocol?
    private var lastHomePage: String?
    /// Home's left-column choice: the Desk has its own title and button.
    private var lastHomeSelection: String?
    private var lastDeskCount: Int?
    private var deskIconTint: NSColor?
    private var lastDeskUpdateSequence = 0
    private var devDemoFired = false
    private let deskTooltip = DeskUpdateTooltipController()
    private var lastBrowserRunning: Bool?
    private var recentReinstalls: [Date] = []
    private var lastViewCounts: Attention.ViewCounts?
    /// The view button apply() last highlighted; a click changes one, which tells pickView which.
    private var viewIndex = 0
    private var lastViewIcons: [String] = []
    private var lastDeskIcon: String?

    /// Fixed-size icons reserve badge space even when the count is zero.
    private static func viewImage(_ symbol: String, count: Int, tint: NSColor? = nil) -> NSImage {
        NSImage(size: NSSize(width: 44, height: 24), flipped: false) { rect in
            let icon = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(paletteColors: [tint ?? .labelColor]))
            // Center the base icon in its full slot. The badge overlaps its corner;
            // reserving space only on the right made every unbadged icon look off-center.
            icon?.draw(in: NSRect(x: 13, y: 3, width: 18, height: 18))
            if count > 0 {
                NSColor.systemOrange.setFill()
                NSBezierPath(ovalIn: NSRect(x: 24, y: 9, width: 16, height: 15)).fill()
                let text = count > 9 ? "9+" : String(count)
                let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.boldSystemFont(ofSize: 9), .foregroundColor: NSColor.white]
                let size = (text as NSString).size(withAttributes: attributes)
                (text as NSString).draw(at: NSPoint(x: 32 - size.width / 2, y: 16.5 - size.height / 2), withAttributes: attributes)
            }
            return true
        }
    }

    /// Globe icon with a subtle green active dot when persistent headless agent-browser is running.
    private static func browserImage(running: Bool) -> NSImage {
        NSImage(size: NSSize(width: 24, height: 22), flipped: false) { _ in
            let icon = NSImage(systemSymbolName: "globe", accessibilityDescription: "Agent Browser")?
                .withSymbolConfiguration(.init(paletteColors: [.labelColor]))
            icon?.draw(in: NSRect(x: 3, y: 2, width: 18, height: 18))
            if running {
                NSColor.systemGreen.setFill()
                NSBezierPath(ovalIn: NSRect(x: 16.5, y: 14.5, width: 6, height: 6)).fill()
            }
            return true
        }
    }

    /// The theme's background (Settings → Appearance) behind the toolbar too, as the SwiftUI
    /// toolbar's background used to be; the system's window color for Standard.
    func applyTheme() {
        guard let window else { return }
        if let color = Theme.currentBackground {
            window.backgroundColor = NSColor(color)
            window.titlebarAppearsTransparent = true
        } else {
            window.backgroundColor = .windowBackgroundColor
            window.titlebarAppearsTransparent = false
        }
    }

    // MARK: - Keeping it current

    private var pendingApply: Task<Void, Never>?
    private var lastApplyAt: ContinuousClock.Instant?

    /// Re-applies the title, the Home icon and which chat items show whenever what they read changes.
    /// Coalesces rapid bursts (e.g. streaming text chunks) to at most once every 200 ms while
    /// keeping isolated user interactions immediate.
    private func track() {
        lastApplyAt = .now
        withObservationTracking { apply() } onChange: { [weak self] in
            Task { @MainActor in self?.scheduleTrack() }
        }
    }

    private func scheduleTrack() {
        guard pendingApply == nil else { return }
        let elapsed = lastApplyAt.map { $0.duration(to: .now) } ?? .milliseconds(200)
        let delay = elapsed >= .milliseconds(200) ? Duration.zero : (.milliseconds(200) - elapsed)
        pendingApply = Task { @MainActor [weak self] in
            if delay > .zero { try? await Task.sleep(for: delay) }
            guard let self, !Task.isCancelled else { return }
            self.pendingApply = nil
            self.track()
        }
    }

    private var showingStudio = false
    private func apply() {
        let client = StudioClient.shared
        let fullWorkspace = client.active && !client.inChats
        if showingStudio != fullWorkspace {
            showingStudio = fullWorkspace
            deskTooltip.dismissImmediately()
            let next: [NSToolbarItem.Identifier] = showingStudio ? [ID.title, .flexibleSpace, ID.studioHost] : defaultItems
            for index in toolbar.items.indices.reversed() { toolbar.removeItem(at: index) }
            for (index, item) in next.enumerated() { toolbar.insertItem(withItemIdentifier: item, at: index) }
        }
        if showingStudio {
            let otherName = ComputerNames.shared.displayName(for: Flavor.otherComputer, fallback: Flavor.otherComputer)
            let name = client.selectedTitle ?? otherName
            titleLabel.stringValue = name
            titleLabel.toolTip = name
            window?.title = name + " — " + otherName
            return
        }
        let overview = model.showingArchive || model.showingAgentBrowser || model.showingSettings || model.showingAutomations || model.showingCommandCenter || model.showingHome
        let session = overview || client.active ? nil : bridge.session
        let desk = model.showingDesk
        let title = model.showingArchive ? "Archived" : model.showingAgentBrowser ? "Agent Browser" : model.showingSettings ? "Settings" : model.showingAutomations ? "Automations" : model.showingCommandCenter ? "Command Center"
            : model.showingHome ? (desk ? "Desk" : "Studios")
            : client.active ? client.selectedTitle ?? ComputerNames.shared.displayName(for: Flavor.otherComputer, fallback: Flavor.otherComputer)
            : model.selected?.title ?? session?.title ?? (model.showingHubs ? (model.hub(model.selectedHubID)?.name ?? "Hubs") : model.showingAgentsSidebar ? "Agents" : Flavor.current.appName)
        if window?.title != title { window?.title = title }
        if titleLabel.stringValue != title { titleLabel.stringValue = title }
        titleLabel.toolTip = title
        // SwiftUI turns the system title back on when some pages appear; keep it off.
        if window?.titleVisibility != .hidden { window?.titleVisibility = .hidden }

        // Which of the left-hand views is showing; none while Settings is.
        if let views = items[ID.views] as? NSToolbarItemGroup {
            let index = model.showingArchive || model.showingSettings || model.showingAutomations || model.showingCommandCenter || desk || model.showingHome ? -1
                : model.showingActivity ? 0
                : model.showingAgentsSidebar ? 3
                : model.showingHubs ? 1
                : model.showingChatsSidebar ? 2 : 0
            // Set here, one or none (Settings, Automations): a select-one group always keeps one.
            viewIndex = index
            for i in views.subitems.indices where views.isSelected(at: i) != (i == index) { views.setSelected(i == index, at: i) }
            let counts = Attention.shared.viewCounts(in: model)
            let icons = MacToolbarView.segments.map { MacViewIcons.shared.icon(for: $0) }
            if counts != lastViewCounts || icons != lastViewIcons {
                lastViewIcons = icons
                lastViewCounts = counts
                let values = [counts.activity, counts.hubs, counts.chats, counts.agents]
                for (i, subitem) in views.subitems.enumerated() {
                    subitem.image = Self.viewImage(icons[i], count: values[i])
                    if i == 0 {
                        subitem.toolTip = "Activity (⌘1)" + (values[i] > 0 ? " · \(values[i]) sessions need you or have new replies" : " · Working sessions and new replies")
                    } else if i == 1 {
                        subitem.toolTip = "Hubs (⌘2)" + (values[i] > 0 ? " · \(values[i]) Hub threads need you or have new replies" : " · Hubs, Spaces, and Playbooks")
                    } else if i == 3 {
                        subitem.toolTip = "Agents (⌘4)" + (values[i] > 0 ? " · \(values[i]) agents need you or have new replies" : " · Scoped Desk Agents")
                    } else {
                        subitem.toolTip = MacToolbarView.segments[i].title + " (⌘3)" + (values[i] > 0 ? " · \(values[i]) sessions need you (unseen replies or pending requests)" : " · Nothing waiting for you")
                    }
                }
            }
        }
        let selected = model.showingSettings ? ID.settings : model.showingAutomations ? ID.automations : model.showingAgentBrowser ? ID.browser : desk ? ID.desk : nil
        if toolbar.selectedItemIdentifier != selected { toolbar.selectedItemIdentifier = selected }

        let browserRunning = AgentBrowserClient.shared.isRunning
        if browserRunning != lastBrowserRunning, let item = items[ID.browser] {
            lastBrowserRunning = browserRunning
            item.image = Self.browserImage(running: browserRunning)
            item.toolTip = "Agent Browser (⌥⌘B) — " + (browserRunning ? "Running (click to view or interact)" : "Stopped (click to open or start)")
        }

        // The Desk's badge: what needs you and what waits to be placed.
        let deskCount = DeskModel.shared.badgeCount(in: model)
        let deskIcon = MacViewIcons.shared.icon(for: .desk)
        if (deskCount != lastDeskCount || deskIcon != lastDeskIcon), let item = items[ID.desk] {
            lastDeskIcon = deskIcon
            lastDeskCount = deskCount
            item.image = Self.viewImage(deskIcon, count: deskCount, tint: deskIconTint)
            item.toolTip = Self.deskTip + (deskCount > 0 ? " · \(deskCount) waiting on you or to be placed" : " · Nothing waiting")
        }

        // Animated status-change tooltip anchored to the Desk icon when items move or update.
        let seq = DeskModel.shared.updateSequence
        if seq != lastDeskUpdateSequence {
            lastDeskUpdateSequence = seq
            let events = DeskModel.shared.drainTooltipEvents()
            if let window, window.isVisible {
                for event in events where !desk || event.isPreview {
                    deskTooltip.enqueue(
                        event,
                        in: window,
                        anchor: { [weak self] in self?.deskButtonScreenRect() },
                        onOpen: { [weak self] opened in
                            guard let self else { return }
                            if let chatID = opened.chatID, let target = self.model.sessions.first(where: { $0.id == chatID }) {
                                self.model.openInCurrentSidebar(target)
                            } else {
                                self.model.showDesk()
                            }
                            self.apply()
                        },
                        onStatusColorChange: { [weak self] tint in
                            guard let self else { return }
                            self.deskIconTint = tint
                            if let item = self.items[ID.desk] {
                                item.image = Self.viewImage(MacViewIcons.shared.icon(for: .desk), count: self.lastDeskCount ?? 0, tint: tint)
                            }
                        }
                    )
                }
            }
        }
        if desk, !deskTooltip.isShowingPreview {
            deskTooltip.dismissImmediately()
        }

        // Global actions keep their place even when there is no single chat to act on.
        items[ID.terminal]?.isEnabled = session != nil
        items[ID.threadSidebar]?.isEnabled = session != nil
    }

    // MARK: - NSToolbarDelegate

    private var defaultItems: [NSToolbarItem.Identifier] {
        guard Flavor.studioConfigured else { return ID.all }
        var ids = ID.all
        ids.insert(ID.studioHost, at: ids.firstIndex(of: ID.pressure) ?? ids.endIndex)
        return ids
    }
    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { defaultItems }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { defaultItems }
    /// The view buttons mark the view that's showing.
    func toolbarSelectableItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { [ID.settings, ID.automations, ID.browser, ID.desk] }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        if let item = items[id] { return item }
        let item: NSToolbarItem
        switch id {
        case ID.studioHost:
            item = hosted(id, "Host", StudioHostPicker(client: .shared))
            item.visibilityPriority = .user
        case ID.sidebar:
            item = button(id, "sidebar.left", "Chats", "The session view with its sidebar; from there, shows or hides the sidebar (\u{2303}\u{2318}S)", #selector(showChats))
        case ID.home:
            item = button(id, "square.grid.2x2", "Home", "Home: your Hubs, projects and sessions", #selector(showHome))
        case ID.studios:
            item = button(id, "paintpalette", "Studios", "Your Studios, as thumbnails", #selector(showStudios))
        case ID.feedback:
            item = button(id, "exclamationmark.bubble", "Feedback", "Feedback: annotate a screenshot of this window, then finish your note in the Chatterbox session", #selector(sendFeedback))
        case ID.settings:
            item = button(id, "gearshape", "Settings", "Settings (\u{2318},)", #selector(toggleSettings))
        case ID.title:
            item = NSToolbarItem(itemIdentifier: id)
            item.view = titleLabel
            item.label = "Title"
            item.isBordered = false
        case ID.views:
            let group = NSToolbarItemGroup(itemIdentifier: id,
                                           images: MacToolbarView.segments.map { Self.viewImage(MacViewIcons.shared.icon(for: $0), count: 0) },
                                           selectionMode: .selectAny, labels: MacToolbarView.segments.map(\.title),
                                           target: self, action: #selector(pickView(_:)))
            group.label = "View"
            group.paletteLabel = "View"
            group.selectedIndex = 0
            item = group
        case ID.newChat:
            item = button(id, "plus", "New Chat", "Start a new chat (⌘N)", #selector(startNewChat))
        case ID.pins:
            item = hosted(id, "Global Pins", GlobalPinsToolbar())
        case ID.remote:
            item = hosted(id, "Remote Control", RemoteSlot(bridge: bridge))
        case ID.usage:
            item = hosted(id, "Account Usage", AccountUsageToolbarButton())
        case ID.images:
            item = button(id, "photo.on.rectangle.angled", "Images", "Every image made in this session", #selector(showImages))
        case ID.terminal:
            item = button(id, "terminal", "Terminal", "A terminal in this session's folder, at the bottom of the window (\u{2303}`)", #selector(toggleTerminal))
            // apply() owns availability; AppKit's action-based validation would
            // re-enable this button on overview pages simply because its target exists.
            item.autovalidates = false
        case ID.threadSidebar:
            item = button(id, "sidebar.right", "About this Thread", "About this thread: status, place, work, outputs, notes and tools (\u{2325}\u{2318}0)", #selector(toggleThreadSidebar))
            item.autovalidates = false
        case ID.pressure:
            item = hosted(id, "Mac load", MacPressureBadge())
            item.isBordered = false
        case ID.automations:
            item = button(id, "clock.arrow.circlepath", "Automations", "All project automations", #selector(toggleAutomations))
        case ID.browser:
            item = button(id, "globe", "Browser", "Agent Browser (⌥⌘B) — View and control the persistent headless browser", #selector(toggleAgentBrowser))
            item.image = Self.browserImage(running: AgentBrowserClient.shared.isRunning)
        case ID.desk:
            let symbol = MacViewIcons.shared.icon(for: .desk)
            item = button(id, symbol, "Desk", Self.deskTip, #selector(showDeskPage))
            item.image = Self.viewImage(symbol, count: 0)
        default:
            return nil
        }
        items[id] = item
        return item
    }

    private func button(_ id: NSToolbarItem.Identifier, _ symbol: String, _ label: String, _ tip: String, _ action: Selector) -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: id)
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        item.label = label
        item.paletteLabel = label
        item.toolTip = tip
        item.isBordered = true
        item.target = self
        item.action = action
        return item
    }

    /// A SwiftUI control, hosted once for the window's life.
    private func hosted(_ id: NSToolbarItem.Identifier, _ label: String, _ content: some View) -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: id)
        let host = NSHostingView(rootView: AnyView(content.environment(model).fixedSize()))
        host.sizingOptions = [.intrinsicContentSize]
        item.view = host
        item.label = label
        item.paletteLabel = label
        return item
    }

    // MARK: - Actions

    @objc private func startNewChat() {
        model.showingAgentsSidebar = false
        model.showingChatsSidebar = true
        AppPreferences.defaults.set(false, forKey: "sidebarChatsCollapsed")
        model.showingAutomations = false
        model.showingAgentBrowser = false
        model.showingHome = false
        model.showingHubs = false
        model.showingActivity = false
        model.showingCommandCenter = false
        model.showingSettings = false
        model.askNewChat()
        apply()
    }

    @objc private func pickView(_ sender: NSToolbarItemGroup) {
        // The clicked button is the one whose highlight no longer matches; clicking the
        // highlighted one turns it off, so it differs too.
        let clicked = sender.subitems.indices.first { sender.isSelected(at: $0) != ($0 == viewIndex) } ?? viewIndex
        switch clicked {
        case 0:
            model.showActivity()
        case 1:
            model.showHubs()
        case 2:
            AppPreferences.defaults.set(false, forKey: "sidebarChatsCollapsed")
            model.showView(.chats)
        case 3:
            model.showView(.agents)
        default:
            model.showActivity()
        }
        apply()
    }

    /// To the chat view; already there in a window too narrow for the sidebar, it slides it over.
    @objc private func showChats() {
        let wasChats = model.showingChatsSidebar || model.showingAgentsSidebar || model.studioSidebarID != nil
        model.studioSidebarID = nil
        model.showingChatsSidebar = false
        model.showingAgentsSidebar = false
        if model.showingArchive || model.showingAgentBrowser || model.showingAutomations || model.showingHome || model.showingHubs || model.showingActivity || model.showingCommandCenter || model.showingSettings {
            model.showingArchive = false; model.showingAgentBrowser = false; model.showingAutomations = false
            model.showingHome = false; model.showingHubs = false; model.showingActivity = false; model.showingCommandCenter = false; model.showingSettings = false
        } else if !wasChats {
            model.sidebarToggleRequest += 1
        }
    }
    @objc private func showHome() {
        // Home opens on Projects; Studios has its own button.
        if AppPreferences.defaults.string(forKey: "macHomePage") == "Studios" { AppPreferences.defaults.set("Projects", forKey: "macHomePage") }
        model.showingHome = true
        apply()
    }
    @objc private func showStudios() {
        AppPreferences.defaults.set("Studios", forKey: "macHomePage")
        model.showingHome = true
        apply()
    }
    @objc private func showDeskPage() { deskTooltip.dismissImmediately(); model.showDesk(); apply() }

    /// Locates the native Desk toolbar button's exact screen frame so the animated status tooltip
    /// points directly up into the Desk icon.
    private func deskButtonScreenRect() -> NSRect? {
        guard let window, let root = window.contentView?.superview else { return nil }
        func findButton(in view: NSView) -> NSView? {
            if let control = view as? NSControl,
               control.action == #selector(showDeskPage),
               control.target as AnyObject? === self {
                return control
            }
            for sub in view.subviews {
                if let match = findButton(in: sub) { return match }
            }
            return nil
        }
        guard let buttonView = findButton(in: root) else { return nil }
        let inWindow = buttonView.convert(buttonView.bounds, to: nil)
        return window.convertToScreen(inWindow)
    }
    private static let deskTip = "Desk: what needs you, work to place, and what's working (\u{2318}0)"
    @objc private func toggleSettings() { model.showingSettings.toggle() }
    @objc private func sendFeedback() { model.startFeedback(from: toolbar.items.first?.view?.window ?? NSApp.keyWindow ?? NSApp.mainWindow) }
    @objc private func toggleAutomations() { model.showingAutomations.toggle(); apply() }
    @objc private func toggleAgentBrowser() {
        if !model.showingAgentBrowser, let sid = model.selected?.id {
            AgentBrowserClient.shared.selectSessionTab(sid)
        }
        model.showingAgentBrowser.toggle()
        apply()
    }
    @objc private func showImages() { bridge.showImages() }
    @objc private func toggleTerminal() { bridge.toggleTerminal() }
    @objc private func toggleThreadSidebar() { model.threadSidebarToggleRequest += 1 }
}

/// The window's keyboard shortcuts that used to live on toolbar buttons. Toolbar items aren't
/// in the window's content, so the shortcuts are kept here, on invisible buttons.
struct WindowToolbarShortcuts: View {
    let bridge: ChatToolbarBridge
    @Environment(AppModel.self) private var model

    var body: some View {
        ZStack {
            Button("Toggle Sidebar") { model.sidebarToggleRequest += 1 }
                .keyboardShortcut("s", modifiers: [.command, .control])
            Button("Terminal") { bridge.toggleTerminal() }
                .keyboardShortcut("`", modifiers: .control)
                .disabled(!bridge.hasChat)
            Button("About this Thread") { model.threadSidebarToggleRequest += 1 }
                .keyboardShortcut("0", modifiers: [.command, .option])
                .disabled(!bridge.hasChat)
            Button("Issues") { bridge.issuesPanel?.toggle() }
                .keyboardShortcut("i", modifiers: [.command, .shift])
                .disabled(bridge.issuesPanel == nil)
        }
        .opacity(0)
        .frame(width: 0, height: 0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
