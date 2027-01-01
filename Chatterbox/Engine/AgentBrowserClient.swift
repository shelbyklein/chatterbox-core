import AppKit
import Foundation
import ImageIO
import Observation

/// On-demand Chrome DevTools Protocol (CDP) client for Chatterbox's persistent `agent-browser`.
///
/// While the Browser view is closed, this does zero streaming and holds no open WebSocket—it only
/// checks `AgentBrowser/state.json` + process liveness to drive the subtle active dot in the toolbar.
/// While open, it streams JPEG frames via `Page.startScreencast`, immediately acks every frame,
/// forwards mouse/scroll/keyboard/paste events, and cleanly stops streaming and clears any viewport
/// override on dismiss so headless Chrome keeps running silently for agents.
@MainActor
@Observable
final class AgentBrowserClient {
    static let shared = AgentBrowserClient()

    struct Tab: Identifiable, Equatable, Codable, Sendable {
        let id: String
        let title: String
        let url: String
        let type: String?
        let webSocketDebuggerUrl: String?
        let faviconUrl: String?

        var displayTitle: String {
            let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
            if let host = URL(string: url)?.host, !host.isEmpty { return host }
            return url.isEmpty ? "New Tab" : url
        }
    }

    struct SavedSite: Identifiable, Equatable, Sendable {
        let id: String
        let name: String
        let url: String
        let secret: String?
    }

    enum ConnectionState: Equatable {
        case stopped
        case starting
        case connecting
        case connected
        case error(String)
    }

    private struct BrowserStateFile: Decodable {
        let pid: Int32?
        let port: UInt16?
        let mode: String?
    }

    private struct SiteRecord: Decodable {
        let name: String?
        let url: String?
        let secret: String?
    }

    // MARK: - Observable UI State

    private(set) var state: ConnectionState = .stopped
    /// True when `agent-browser`'s persistent Chrome appears to be running (drives toolbar dot).
    private(set) var isRunning = false
    /// `"headless"`, `"visible"`, or `"stopped"`.
    private(set) var browserMode: String = "stopped"
    private(set) var tabs: [Tab] = []
    private(set) var groups: [Companion.BrowserTabGroup] = []
    private(set) var selectedTabID: String? {
        didSet { if oldValue != selectedTabID { noteViewedTab() } }
    }
    @ObservationIgnored private var lastViewReport = Date.distantPast

    private func noteViewedTab() {
        guard isAttached, let id = selectedTabID else { return }
        lastViewReport = Date()
        BrowserHousekeeping.shared.viewed(id, onMac: true)
    }

    func tabLibrary(_ request: BrowserLibrary.Request) async throws -> BrowserLibrary {
        var request = request
        if isAttached { request.current = selectedTabID }
        if RuntimeClient.usesDaemon {
            let reply = try await RuntimeClient.shared.request("browserLibrary", body: .value(request), timeout: .seconds(60))
            return try reply.decode(BrowserLibrary.self)
        }
        return try await BrowserHousekeeping.shared.perform(request) { CompanionServer.shared.model?.sessions ?? [] }
    }

    func showLibraryResult(_ row: BrowserLibrary.Row) {
        if row.saved != nil, let id = row.groupID { restoreGroup(id); return }
        Task {
            await refreshTabs()
            if let tab = tabs.first(where: { $0.id == row.id }) { selectTab(tab) }
        }
    }
    private(set) var currentURL: String = ""
    private(set) var currentTitle: String = ""
    private(set) var canGoBack = false
    private(set) var canGoForward = false
    private(set) var currentFrame: NSImage?
    private(set) var viewportWidth: CGFloat = 1440
    private(set) var viewportHeight: CGFloat = 960
    private(set) var savedSites: [SavedSite] = []
    private(set) var busyAction: String?
    private(set) var pendingSecretPrompt: Companion.BrowserPendingLogin? = nil
    private(set) var savedSecretBanner: String? = nil
    private(set) var savedBannerIsGood = true
    var fitWindow = true {
        didSet {
            guard fitWindow != oldValue else { return }
            Task { try? await applyViewportMode() }
        }
    }

    // MARK: - Internal CDP Transport

    @ObservationIgnored private var attachCount = 0
    private var isAttached: Bool { attachCount > 0 }
    @ObservationIgnored private var wsTask: URLSessionWebSocketTask?
    @ObservationIgnored private var connectedTabID: String?
    @ObservationIgnored private var receiveTask: Task<Void, Never>?
    @ObservationIgnored private var tabPollTask: Task<Void, Never>?
    @ObservationIgnored private var statusMonitorTask: Task<Void, Never>?
    @ObservationIgnored private var fitDebounceTask: Task<Void, Never>?
    @ObservationIgnored private var nextMessageID = 1
    /// The screenshot Chrome is taking, by its message.
    @ObservationIgnored private var stillID: Int?
    @ObservationIgnored private var pendingCalls: [Int: CheckedContinuation<[String: Any], Error>] = [:]
    @ObservationIgnored private var lastFitSize: CGSize = .zero
    @ObservationIgnored private var lastBackingScale: CGFloat = max(1, NSScreen.main?.backingScaleFactor ?? 2)
    @ObservationIgnored private var frameDecodeSeq = 0
    @ObservationIgnored private var pendingRestoreGroupID: String?
    @ObservationIgnored var sessionTitleLookup: ((UUID) -> String?)?
    @ObservationIgnored private var stagedLogin: BrowserCredentialHelper.StagedCapture? = nil
    @ObservationIgnored private var presentedLogin: BrowserCredentialHelper.StagedCapture? = nil
    @ObservationIgnored private var lastUsernameByHost: [String: String] = [:]
    @ObservationIgnored private var loginPromptTask: Task<Void, Never>? = nil
    @ObservationIgnored private var savedBannerTask: Task<Void, Never>? = nil
    @ObservationIgnored private let urlSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 4
        cfg.timeoutIntervalForResource = 10
        return URLSession(configuration: cfg)
    }()

    static let defaultViewportWidth = 1440
    static let defaultViewportHeight = 960

    private init() {
        refreshLocalStatus()
        loadSavedSites()
        startStatusMonitor()
    }

    // MARK: - Paths & Configuration

    var browserRoot: URL {
        if let dir = ProcessInfo.processInfo.environment["CHATTERBOX_BROWSER_DIR"], !dir.isEmpty {
            return URL(fileURLWithPath: dir, isDirectory: true)
        }
        if let dataDir = ProcessInfo.processInfo.environment["CHATTERBOX_DATA_DIR"], !dataDir.isEmpty {
            return URL(fileURLWithPath: dataDir, isDirectory: true).appendingPathComponent("AgentBrowser", isDirectory: true)
        }
        return Flavor.current.agentBrowserDirectory
    }

    var stateFileURL: URL { browserRoot.appendingPathComponent("state.json") }
    var sitesFileURL: URL { browserRoot.appendingPathComponent("sites.json") }
    var sessionTabsFileURL: URL { browserRoot.appendingPathComponent("session-tabs.json") }
    var downloadsDirectoryURL: URL { browserRoot.appendingPathComponent("Downloads", isDirectory: true) }
    var groupStore: BrowserTabGroupStore { BrowserTabGroupStore(browserRoot: browserRoot) }

    /// Looks up the active CDP tab ID assigned to a Chatterbox session's group, if any.
    func tabID(forSession chatID: UUID) -> String? {
        let store = groupStore
        let loaded = store.loadGroups()
        let sid = chatID.uuidString
        if let g = store.groupForSession(sid, in: loaded) {
            if let active = g.activeTabID, g.tabIDs.contains(active) { return active }
            if let first = g.tabIDs.first { return first }
        }
        return nil
    }

    func group(forSession chatID: UUID) -> Companion.BrowserTabGroup? {
        let lower = chatID.uuidString.lowercased()
        return groups.first { $0.sessionID?.lowercased() == lower }
    }

    func tabCount(forSession chatID: UUID) -> Int {
        guard let g = group(forSession: chatID) else { return 0 }
        return !g.tabIDs.isEmpty ? g.tabIDs.count : g.savedTabs.count
    }

    func group(containing tabID: String) -> Companion.BrowserTabGroup? {
        groups.first { $0.tabIDs.contains(tabID) }
    }

    /// Test renders only (tests/agent-browser-tabs): shows these tabs and groups as if Chrome were
    /// running, without attaching to it.
    func showForTesting(tabs: [Tab], groups: [Companion.BrowserTabGroup], selectedTabID: String?) {
        self.tabs = tabs
        self.groups = groups
        self.selectedTabID = selectedTabID
        isRunning = true
    }

    /// Test helper: stages and presents a login prompt without requiring live Chrome.
    func showPendingLoginForTesting(_ capture: BrowserCredentialHelper.StagedCapture) {
        if let prompt = SecretVault.shared.pendingBrowserLogin(for: capture, sitesFileURL: sitesFileURL) {
            presentedLogin = capture
            pendingSecretPrompt = prompt
        }
    }

    /// Selects the active tab in `chatID`'s group (or schedules on-demand restore of its saved
    /// tabs if Chrome restarted since it was last used) before/while showing the browser.
    func selectSessionTab(_ chatID: UUID) {
        linkOpensView = false
        let store = groupStore
        let loaded = store.loadGroups()
        let sid = chatID.uuidString
        guard let g = store.groupForSession(sid, in: loaded) else { return }
        if g.collapsed {
            groups = store.setCollapsed(false, forGroup: g.id)
        }
        if let active = (g.activeTabID.flatMap { g.tabIDs.contains($0) ? $0 : nil }) ?? g.tabIDs.first {
            selectedTabID = active
            if isAttached {
                Task { await refreshTabs(autoConnect: true) }
            }
        } else if g.isRestorable {
            pendingRestoreGroupID = g.id
            if isAttached, isRunning {
                restoreGroup(g.id)
            }
        }
    }

    private struct PendingLink { var link: BrowserLink; var chat: UUID?; var number: Int }
    /// A link waiting for the browser to be running and shown.
    @ObservationIgnored private var pendingLink: PendingLink?
    @ObservationIgnored private var linkNumber = 0
    /// A link was opened and the browser it shows in hasn't appeared yet.
    @ObservationIgnored private var linkOpensView = false

    /// Opens what an Agent Browser link asks for (BrowserLink): its tab as it is, or its page in a
    /// tab of its own. Starts the browser if it's stopped. Without a tab or page, the chat's usual tab.
    func open(_ link: BrowserLink, forSession chatID: UUID? = nil) {
        linkNumber += 1
        guard !link.isPlain else {
            pendingLink = nil
            if let chatID { selectSessionTab(chatID) }
            return
        }
        pendingLink = PendingLink(link: link, chat: chatID, number: linkNumber)
        linkOpensView = true
        refreshLocalStatus()
        if !isRunning {
            startBrowser()
        } else if isAttached {
            Task { await refreshTabs(autoConnect: true) }
        }
    }

    /// The browser appeared for this chat: its usual tab, unless a link opened it.
    func showSessionTab(_ chatID: UUID) {
        if linkOpensView { linkOpensView = false; return }
        selectSessionTab(chatID)
    }

    private func follow(_ pending: PendingLink) async {
        let store = groupStore
        var canRestore = true
        for _ in 0..<3 {
            let pages = tabs.map { BrowserLink.Page(id: $0.id, url: $0.url) }
            switch pending.link.step(tabs: pages, groups: groups, chat: pending.chat?.uuidString, canRestore: canRestore) {
            case .select(let id, let byAddress):
                await show(id, for: pending)
                if byAddress, selectedTabID == id { await reloadIfFileChanged() }
                return
            case .restore(let group, let showing):
                canRestore = false
                let shown = await performRestoreGroup(group, showing: showing)
                guard pending.number == linkNumber else { return }
                if showing != nil, let shown { await show(shown, for: pending); return }
            case .open(let url, let home, let empty):
                var id = empty
                if let empty, let tab = tabs.first(where: { $0.id == empty }) {
                    selectedTabID = empty
                    await connectToTab(tab)
                    if (try? await sendCDP("Page.navigate", params: ["url": url])) == nil { id = nil }
                }
                if id == nil { id = await createChromeTab(url: url) }
                guard let id else {
                    showLinkBanner("That page couldn’t be opened.")
                    await refreshTabs(autoConnect: true)
                    return
                }
                let live = BrowserTabGroupStore.LiveTab(id: id, title: "", url: url)
                switch home {
                case .group(let group): groups = store.assignTab(live, toGroup: group)
                case .newGroup(let chat):
                    let title = pending.chat.flatMap { sessionTitleLookup?($0) }
                    _ = store.createGroup(name: title ?? "Session", sessionID: chat, initialTab: live)
                case .ungrouped: break
                }
                guard pending.number == linkNumber else { return }
                await show(id, for: pending)
                return
            case .usual(let closed):
                if closed { showLinkBanner("That tab was closed.") }
                if let chat = pending.chat { selectSessionTab(chat) }
                await refreshTabs(autoConnect: true)
                return
            }
        }
    }

    /// Shows a tab a link led to. The list read meanwhile may be from before the tab was there, and
    /// then another one gets chosen: looked at again, once.
    private func show(_ id: String, for pending: PendingLink) async {
        let store = groupStore
        store.setActiveTab(id)
        if let group = store.loadGroups().first(where: { $0.tabIDs.contains(id) }), group.collapsed {
            _ = store.setCollapsed(false, forGroup: group.id)
        }
        for _ in 0..<2 {
            selectedTabID = id
            await refreshTabs(autoConnect: true)
            guard pending.number == linkNumber, selectedTabID != id else { return }
            try? await Task.sleep(for: .milliseconds(200))
            guard pending.number == linkNumber else { return }
        }
        if !tabs.contains(where: { $0.id == id }) { showLinkBanner("That tab was closed.") }
    }

    private func reloadIfFileChanged() async {
        guard currentURL.lowercased().hasPrefix("file:"),
              let reply = try? await sendCDP("Runtime.evaluate", params: ["expression": "performance.timeOrigin", "returnByValue": true]),
              let loaded = (reply["result"] as? [String: Any])?["value"] as? Double,
              BrowserLink.fileChanged(currentURL, since: loaded) else { return }
        reload()
    }

    var activePort: UInt16 {
        if let env = ProcessInfo.processInfo.environment["CHATTERBOX_BROWSER_PORT"], let parsed = UInt16(env) {
            return parsed
        }
        if let data = try? Data(contentsOf: stateFileURL),
           let parsed = try? JSONDecoder().decode(BrowserStateFile.self, from: data),
           let port = parsed.port {
            return port
        }
        return Flavor.current.agentBrowserPort
    }

    private var baseHTTPURL: String { "http://127.0.0.1:\(activePort)" }

    /// Lightweight local status check (reads state.json + tab-groups.json + kill(pid, 0) — zero network sockets).
    func refreshLocalStatus() {
        if let data = try? Data(contentsOf: stateFileURL),
           let parsed = try? JSONDecoder().decode(BrowserStateFile.self, from: data),
           let pid = parsed.pid, pid > 1, kill(pid, 0) == 0 {
            isRunning = true
            browserMode = parsed.mode ?? "headless"
        } else if !isAttached {
            isRunning = false
            browserMode = "stopped"
        }
        if !isAttached {
            let loaded = groupStore.loadGroups()
            if loaded != groups {
                groups = loaded
            }
        }
    }

    private func startStatusMonitor() {
        statusMonitorTask?.cancel()
        statusMonitorTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard !Task.isCancelled, let self else { break }
                if !self.isAttached {
                    self.refreshLocalStatus()
                }
            }
        }
    }

    func loadSavedSites() {
        var merged: [String: SavedSite] = [
            "reviewstudio": SavedSite(id: "reviewstudio", name: "ReviewStudio", url: "https://app.reviewstudio.com", secret: "REVIEWSTUDIO"),
        ]
        if let data = try? Data(contentsOf: sitesFileURL),
           let raw = try? JSONDecoder().decode([String: SiteRecord].self, from: data) {
            for (id, rec) in raw {
                guard let url = rec.url, !url.isEmpty else { continue }
                let label = (rec.name?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? id
                merged[id] = SavedSite(id: id, name: label, url: url, secret: rec.secret)
            }
        }
        savedSites = merged.values.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    // MARK: - On-Demand Lifecycle

    func attach() {
        attachCount += 1
        loadSavedSites()
        refreshLocalStatus()
        guard attachCount == 1 else {
            Task { await refreshTabs(autoConnect: connectedTabID == nil) }
            return
        }
        Task { await connectAndPoll() }
    }

    func detach() {
        guard attachCount > 0 else { return }
        attachCount -= 1
        guard attachCount == 0 else { return }
        tabPollTask?.cancel()
        tabPollTask = nil
        fitDebounceTask?.cancel()
        fitDebounceTask = nil
        clearPendingCredentials()
        lastFitSize = .zero
        let taskToClose = wsTask
        tearDownSocket(clearFrame: true)
        if let taskToClose {
            // Best-effort stopScreencast + clearDeviceMetricsOverride before closing socket: the
            // viewer's size and density (set in both modes) go with it, so agents get the page as before.
            Task.detached(priority: .utility) {
                let clear = #"{"id":999998,"method":"Emulation.clearDeviceMetricsOverride","params":{}}"#
                try? await taskToClose.send(.string(clear))
                let stop = #"{"id":999999,"method":"Page.stopScreencast","params":{}}"#
                try? await taskToClose.send(.string(stop))
                try? await Task.sleep(for: .milliseconds(40))
                taskToClose.cancel(with: .normalClosure, reason: nil)
            }
        }
        refreshLocalStatus()
    }

    private func tearDownSocket(clearFrame: Bool) {
        receiveTask?.cancel()
        receiveTask = nil
        wsTask?.cancel(with: .normalClosure, reason: nil)
        wsTask = nil
        connectedTabID = nil
        let pending = pendingCalls
        pendingCalls.removeAll()
        for (_, cont) in pending {
            cont.resume(throwing: CancellationError())
        }
        if clearFrame {
            currentFrame = nil
        }
    }

    private func connectAndPoll() async {
        guard isAttached else { return }
        if state != .starting {
            state = .connecting
        }
        await refreshTabs(autoConnect: true)
        tabPollTask?.cancel()
        tabPollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled, let self, self.isAttached else { break }
                await self.refreshTabs(autoConnect: self.connectedTabID == nil)
            }
        }
    }

    func refreshTabs(autoConnect: Bool = false) async {
        guard let url = URL(string: "\(baseHTTPURL)/json/list") else { return }
        do {
            var req = URLRequest(url: url)
            req.timeoutInterval = 2.5
            let (data, response) = try await urlSession.data(for: req)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                handleDisconnected()
                return
            }
            let decoded = try JSONDecoder().decode([Tab].self, from: data)
            let pages = decoded.filter { ($0.type ?? "page") == "page" && $0.webSocketDebuggerUrl != nil }
            isRunning = true
            // A window can return to headless entirely between two successful polls.
            refreshLocalStatus()
            if browserMode == "stopped" { browserMode = "headless" }
            tabs = pages
            if Date().timeIntervalSince(lastViewReport) > 10 { noteViewedTab() }
            let live = pages.map { BrowserTabGroupStore.LiveTab(id: $0.id, title: $0.title, url: $0.url) }
            groups = groupStore.reconcile(liveTabs: live, sessionTitleLookup: sessionTitleLookup)
            // A link waits until the browser shows, and decides itself what to reopen.
            if let pending = pendingLink {
                if isAttached {
                    pendingLink = nil
                    pendingRestoreGroupID = nil
                    await follow(pending)
                    return
                }
            } else if let restoreID = pendingRestoreGroupID {
                pendingRestoreGroupID = nil
                if let g = groups.first(where: { $0.id == restoreID }), g.isRestorable {
                    await performRestoreGroup(restoreID)
                    return
                }
            }
            if let current = selectedTabID, let match = pages.first(where: { $0.id == current }) {
                if currentURL.isEmpty || connectedTabID != match.id { currentURL = match.url }
                currentTitle = match.displayTitle
                if autoConnect || connectedTabID != match.id {
                    await connectToTab(match)
                }
            } else if let first = pages.first {
                selectedTabID = first.id
                currentURL = first.url
                currentTitle = first.displayTitle
                if autoConnect || connectedTabID != first.id {
                    await connectToTab(first)
                }
            } else {
                selectedTabID = nil
                tearDownSocket(clearFrame: true)
                state = .connected
            }
        } catch {
            handleDisconnected()
        }
    }

    private func handleDisconnected() {
        tearDownSocket(clearFrame: true)
        tabs = []
        groups = groupStore.loadGroups().map { g in
            var copy = g
            copy.tabIDs = []
            copy.activeTabID = nil
            return copy
        }
        selectedTabID = nil
        isRunning = false
        browserMode = "stopped"
        if state != .starting {
            state = .stopped
        }
    }

    private func connectToTab(_ tab: Tab) async {
        guard isAttached, let wsString = tab.webSocketDebuggerUrl, let wsURL = URL(string: wsString) else { return }
        if connectedTabID == tab.id, wsTask != nil { return }

        if let old = wsTask {
            // Stop screencast on previous tab cleanly.
            let stop = #"{"id":999997,"method":"Page.stopScreencast","params":{}}"#
            try? await old.send(.string(stop))
        }
        tearDownSocket(clearFrame: false)

        state = .connecting
        selectedTabID = tab.id
        currentURL = tab.url
        currentTitle = tab.displayTitle

        let task = urlSession.webSocketTask(with: wsURL)
        task.maximumMessageSize = 32 * 1024 * 1024
        wsTask = task
        connectedTabID = tab.id
        task.resume()

        startReceiveLoop(for: task, tabID: tab.id)

        do {
            _ = try await sendCDP("Page.enable")
            _ = try? await sendCDP("Runtime.enable")
            _ = try? await sendCDP("Runtime.addBinding", params: ["name": BrowserCredentialHelper.bindingName])
            _ = try? await sendCDP("Page.addScriptToEvaluateOnNewDocument", params: ["source": BrowserCredentialHelper.captureScript])
            _ = try? await sendCDP("Runtime.evaluate", params: ["expression": BrowserCredentialHelper.captureScript, "silent": true])
            _ = try? await sendCDP("Emulation.setFocusEmulationEnabled", params: ["enabled": true])
            try await applyViewportMode()
            await refreshNavigationHistory()
            if isAttached, connectedTabID == tab.id {
                state = .connected
                // Seed an immediate lossless frame for static background tabs so switching tabs never stalls.
                if let res = await captureStill(),
                   isAttached, connectedTabID == tab.id,
                   let b64 = res["data"] as? String,
                   let data = Data(base64Encoded: b64),
                   let img = NSImage(data: data) {
                    currentFrame = img
                }
            }
        } catch {
            if isAttached, connectedTabID == tab.id {
                state = .error(error.localizedDescription)
            }
        }
    }

    private func startReceiveLoop(for task: URLSessionWebSocketTask, tabID: String) {
        receiveTask?.cancel()
        receiveTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    let message = try await task.receive()
                    guard !Task.isCancelled, let self, self.wsTask === task else { break }
                    let rawData: Data
                    switch message {
                    case .string(let s): rawData = Data(s.utf8)
                    case .data(let d): rawData = d
                    @unknown default: continue
                    }
                    self.handleCDPMessage(rawData, tabID: tabID)
                } catch {
                    guard !Task.isCancelled, let self, self.wsTask === task else { break }
                    self.tearDownSocket(clearFrame: false)
                    await self.refreshTabs(autoConnect: true)
                    break
                }
            }
        }
    }

    private func handleCDPMessage(_ data: Data, tabID: String) {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        if let id = obj["id"] as? Int, let cont = pendingCalls.removeValue(forKey: id) {
            if let err = obj["error"] as? [String: Any] {
                let msg = (err["message"] as? String) ?? "CDP error"
                cont.resume(throwing: NSError(domain: "AgentBrowserCDP", code: -1, userInfo: [NSLocalizedDescriptionKey: msg]))
            } else {
                cont.resume(returning: (obj["result"] as? [String: Any]) ?? [:])
            }
            return
        }
        guard let method = obj["method"] as? String else { return }
        let params = (obj["params"] as? [String: Any]) ?? [:]
        switch method {
        case "Page.screencastFrame":
            guard let sessionId = params["sessionId"] as? Int,
                  let b64 = params["data"] as? String else { return }
            // Ack immediately so Chrome continues delivering frames smoothly.
            sendCDPFireAndForget("Page.screencastFrameAck", params: ["sessionId": sessionId])
            if stillID != nil { return }
            if let meta = params["metadata"] as? [String: Any] {
                if let w = meta["deviceWidth"] as? Double, w > 0 { viewportWidth = CGFloat(w) }
                if let h = meta["deviceHeight"] as? Double, h > 0 { viewportHeight = CGFloat(h) }
            }
            frameDecodeSeq += 1
            let seq = frameDecodeSeq
            Task.detached(priority: .userInitiated) {
                guard let jpeg = Data(base64Encoded: b64),
                      let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
                      let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return }
                let image = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
                await MainActor.run { [weak self] in
                    guard let self, self.isAttached, self.connectedTabID == tabID, seq >= self.frameDecodeSeq - 1 else { return }
                    self.currentFrame = image
                }
            }
        case "Page.javascriptDialogOpening":
            // Nothing here can show the page's own pop-up, and the page is frozen until it's answered.
            // Closing it never agrees to anything: an alert's OK, or Cancel.
            sendCDPFireAndForget("Page.handleJavaScriptDialog", params: ["accept": (params["type"] as? String) == "alert"])
        case "Page.frameNavigated":
            if let frame = params["frame"] as? [String: Any], frame["parentId"] == nil,
               let url = frame["url"] as? String {
                repairAfterStill()
                currentURL = url
                handleNavigationForStagedLogin(url: url)
                Task {
                    await refreshNavigationHistory()
                    await refreshTabs(autoConnect: false)
                }
            }
        case "Page.navigatedWithinDocument":
            if let url = params["url"] as? String {
                currentURL = url
                handleNavigationForStagedLogin(url: url)
                Task { await refreshNavigationHistory() }
            }
        case "Page.loadEventFired":
            sendCDPFireAndForget("Runtime.evaluate", params: ["expression": BrowserCredentialHelper.captureScript, "silent": true])
            Task {
                await refreshNavigationHistory()
                await refreshTabs(autoConnect: false)
            }
        case "Runtime.bindingCalled":
            if (params["name"] as? String) == BrowserCredentialHelper.bindingName,
               let payload = params["payload"] as? String {
                handleCredentialBindingPayload(payload)
            }
        default:
            break
        }
    }

    @discardableResult
    private func sendCDP(_ method: String, params: [String: Any] = [:]) async throws -> [String: Any] {
        guard let task = wsTask else {
            throw NSError(domain: "AgentBrowserCDP", code: -2, userInfo: [NSLocalizedDescriptionKey: "Not connected to browser tab."])
        }
        let id = nextMessageID
        nextMessageID += 1
        let payload: [String: Any] = ["id": id, "method": method, "params": params]
        let data = try JSONSerialization.data(withJSONObject: payload)
        let text = String(decoding: data, as: UTF8.self)
        return try await withCheckedThrowingContinuation { cont in
            pendingCalls[id] = cont
            task.send(.string(text)) { [weak self] err in
                if let err {
                    Task { @MainActor in
                        if let pending = self?.pendingCalls.removeValue(forKey: id) {
                            pending.resume(throwing: err)
                        }
                    }
                }
            }
        }
    }

    private func sendCDPFireAndForget(_ method: String, params: [String: Any] = [:]) {
        guard let task = wsTask else { return }
        let id = nextMessageID
        nextMessageID += 1
        let payload: [String: Any] = ["id": id, "method": method, "params": params]
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return }
        let text = String(decoding: data, as: UTF8.self)
        task.send(.string(text)) { _ in }
    }

    // MARK: - Viewport & Screencast

    /// The page at its sharpest. While Chrome takes it the page is doubled in size, for the live
    /// frames and for clicks; cut off by a navigation it stays that way until the size is set again
    /// (`frameNavigated`), so every later click would miss.
    private func captureStill() async -> [String: Any]? {
        while stillID != nil { try? await Task.sleep(for: .milliseconds(10)) }
        let id = nextMessageID   // the one sendCDP gives it
        stillID = id
        let still = try? await sendCDP("Page.captureScreenshot", params: ["format": "png"])
        if stillID == id { stillID = nil }
        return still
    }

    private func repairAfterStill() {
        guard let id = stillID else { return }
        stillID = nil
        pendingCalls.removeValue(forKey: id)?.resume(throwing: CancellationError())
        Task { try? await applyViewportMode() }
    }

    func updateFitContainerSize(_ size: CGSize, backingScale: CGFloat? = nil) {
        let clamped = CGSize(width: max(360, floor(size.width)), height: max(280, floor(size.height)))
        let nextScale = max(1, backingScale ?? lastBackingScale)
        let sizeChanged = abs(clamped.width - lastFitSize.width) >= 2 || abs(clamped.height - lastFitSize.height) >= 2
        let scaleChanged = abs(nextScale - lastBackingScale) >= 0.1
        guard sizeChanged || scaleChanged else { return }
        lastFitSize = clamped
        lastBackingScale = nextScale
        guard fitWindow, isAttached, wsTask != nil else { return }
        fitDebounceTask?.cancel()
        fitDebounceTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(90))
            guard !Task.isCancelled, let self else { return }
            try? await self.applyViewportMode()
        }
    }

    private func applyViewportMode() async throws {
        // A size set while Chrome takes a picture is undone when it finishes.
        let start = Date()
        while stillID != nil, Date().timeIntervalSince(start) < 1 { try? await Task.sleep(for: .milliseconds(10)) }
        guard wsTask != nil else { return }
        let targetWidth: Int
        let targetHeight: Int
        // Frames at the window's own display density (Shelby, 2026-12-08 / 2026-12-10):
        // match exact physical Retina pixels with lossless PNG so UI text never blurs.
        let density = Double(max(1, lastBackingScale))
        if fitWindow, lastFitSize.width >= 360, lastFitSize.height >= 280 {
            targetWidth = Int(lastFitSize.width)
            targetHeight = Int(lastFitSize.height)
            _ = try? await sendCDP("Emulation.setDeviceMetricsOverride", params: [
                "width": targetWidth,
                "height": targetHeight,
                "deviceScaleFactor": density,
                "mobile": false,
            ])
        } else {
            targetWidth = Self.defaultViewportWidth
            targetHeight = Self.defaultViewportHeight
            if browserMode == "visible" {
                // A real Chrome window draws itself at the screen's density already.
                _ = try? await sendCDP("Emulation.clearDeviceMetricsOverride")
            } else {
                _ = try? await sendCDP("Emulation.setDeviceMetricsOverride", params: [
                    "width": targetWidth,
                    "height": targetHeight,
                    "deviceScaleFactor": density,
                    "mobile": false,
                ])
            }
        }
        viewportWidth = CGFloat(targetWidth)
        viewportHeight = CGFloat(targetHeight)
        let seqBefore = frameDecodeSeq
        let tabAtResize = connectedTabID
        _ = try? await sendCDP("Page.stopScreencast")
        _ = try await sendCDP("Page.startScreencast", params: [
            "format": "png",
            "maxWidth": Int((Double(targetWidth) * density).rounded()),
            "maxHeight": Int((Double(targetHeight) * density).rounded()),
            "everyNthFrame": 1,
        ])
        // Static pages may not emit a screencast frame after a resize; capture one lossless PNG
        // so the pane snaps to exact-pixel sharpness immediately.
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard let self, self.isAttached, self.connectedTabID == tabAtResize, self.frameDecodeSeq == seqBefore else { return }
            if let res = await self.captureStill(),
               self.isAttached, self.connectedTabID == tabAtResize,
               let b64 = res["data"] as? String,
               let data = Data(base64Encoded: b64),
               let img = NSImage(data: data) {
                self.currentFrame = img
            }
        }
    }

    // MARK: - Navigation & Tabs

    func selectTab(_ tab: Tab) {
        groupStore.setActiveTab(tab.id)
        if let idx = groups.firstIndex(where: { $0.tabIDs.contains(tab.id) }) {
            groups[idx].activeTabID = tab.id
        }
        guard tab.id != selectedTabID || connectedTabID != tab.id else { return }
        selectedTabID = tab.id
        Task { await connectToTab(tab) }
    }

    func navigate(to rawInput: String) {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let target: String
        if trimmed.contains("://") || trimmed.hasPrefix("about:") || trimmed.hasPrefix("data:") {
            target = trimmed
        } else if !trimmed.contains(" ") && (trimmed.contains(".") || trimmed.hasPrefix("localhost")) {
            target = trimmed.hasPrefix("localhost") ? "http://\(trimmed)" : "https://\(trimmed)"
        } else {
            let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? trimmed
            target = "https://www.google.com/search?q=\(encoded)"
        }
        currentURL = target
        Task {
            _ = try? await sendCDP("Page.navigate", params: ["url": target])
            try? await Task.sleep(for: .milliseconds(300))
            await refreshNavigationHistory()
            await refreshTabs(autoConnect: false)
        }
    }

    func reload() {
        sendCDPFireAndForget("Page.reload")
    }

    func goBack() {
        Task { await navigateHistory(delta: -1) }
    }

    func goForward() {
        Task { await navigateHistory(delta: 1) }
    }

    private func refreshNavigationHistory() async {
        guard let result = try? await sendCDP("Page.getNavigationHistory"),
              let idx = result["currentIndex"] as? Int,
              let entries = result["entries"] as? [[String: Any]] else { return }
        canGoBack = idx > 0
        canGoForward = idx + 1 < entries.count
        if idx >= 0, idx < entries.count {
            if let url = entries[idx]["url"] as? String { currentURL = url }
            if let title = entries[idx]["title"] as? String, !title.isEmpty { currentTitle = title }
        }
    }

    private func navigateHistory(delta: Int) async {
        guard let result = try? await sendCDP("Page.getNavigationHistory"),
              let idx = result["currentIndex"] as? Int,
              let entries = result["entries"] as? [[String: Any]] else { return }
        let targetIdx = idx + delta
        guard targetIdx >= 0, targetIdx < entries.count,
              let entryID = entries[targetIdx]["id"] as? Int else { return }
        _ = try? await sendCDP("Page.navigateToHistoryEntry", params: ["entryId": entryID])
        await refreshNavigationHistory()
    }

    func newTab(url initialURL: String = "about:blank", inGroup groupID: String? = nil, sessionID: UUID? = nil, sessionTitle: String? = nil) {
        Task {
            guard let createdID = await createChromeTab(url: initialURL) else {
                await refreshTabs(autoConnect: true)
                return
            }
            selectedTabID = createdID
            let live = BrowserTabGroupStore.LiveTab(id: createdID, title: "", url: initialURL)
            if let groupID {
                groups = groupStore.assignTab(live, toGroup: groupID)
            } else if let sessionID {
                let g = groupStore.createGroup(name: sessionTitle ?? "Session", sessionID: sessionID.uuidString, initialTab: live)
                groups = groupStore.loadGroups()
                _ = g
            }
            await refreshTabs(autoConnect: true)
        }
    }

    private func createChromeTab(url initialURL: String) async -> String? {
        // Everything encoded: Chrome takes the address to end at a bare "&" or "#".
        let encoded = initialURL.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "about:blank"
        if let endpoint = URL(string: "\(baseHTTPURL)/json/new?\(encoded)") {
            var req = URLRequest(url: endpoint)
            req.httpMethod = "PUT"
            if let (data, resp) = try? await urlSession.data(for: req),
               (resp as? HTTPURLResponse)?.statusCode == 200,
               let tab = try? JSONDecoder().decode(Tab.self, from: data) {
                return tab.id
            }
        }
        if let res = try? await sendCDP("Target.createTarget", params: ["url": initialURL]),
           let targetID = res["targetId"] as? String {
            return targetID
        }
        return nil
    }

    func closeTab(_ tab: Tab) {
        closeUsingLibrary(.init(action: .close, id: tab.id))
    }

    private func closeUsingLibrary(_ request: BrowserLibrary.Request) {
        Task {
            do {
                let library = try await tabLibrary(request)
                if let id = selectedTabID, !library.rows.contains(where: { $0.id == id }) {
                    tearDownSocket(clearFrame: true)
                    selectedTabID = nil
                }
                if request.action == .closeGroup, let message = library.message { showSavedSecretBanner(message) }
                await refreshTabs(autoConnect: connectedTabID == nil)
            } catch { showSavedSecretBanner(error.localizedDescription) }
        }
    }

    // MARK: - Tab Groups

    @discardableResult
    func createGroup(name: String, color: String? = nil, sessionID: UUID? = nil, initialTab: Tab? = nil) -> Companion.BrowserTabGroup {
        let live = initialTab.map { BrowserTabGroupStore.LiveTab(id: $0.id, title: $0.title, url: $0.url) }
        let created = groupStore.createGroup(name: name, color: color, sessionID: sessionID?.uuidString, initialTab: live)
        groups = groupStore.loadGroups()
        return created
    }

    func assignTab(_ tab: Tab, toGroup groupID: String?) {
        let live = BrowserTabGroupStore.LiveTab(id: tab.id, title: tab.title, url: tab.url)
        groups = groupStore.assignTab(live, toGroup: groupID)
    }

    func assignTab(_ tab: Tab, toSession sessionID: UUID, sessionTitle: String) {
        let live = BrowserTabGroupStore.LiveTab(id: tab.id, title: tab.title, url: tab.url)
        _ = groupStore.createGroup(name: sessionTitle, sessionID: sessionID.uuidString, initialTab: live)
        groups = groupStore.loadGroups()
    }

    func renameGroup(_ groupID: String, to name: String) {
        groups = groupStore.renameGroup(groupID, to: name)
    }

    func setGroupColor(_ color: String, forGroup groupID: String) {
        groups = groupStore.setColor(color, forGroup: groupID)
    }

    func toggleGroupCollapsed(_ groupID: String) {
        guard let g = groups.first(where: { $0.id == groupID }) else { return }
        groups = groupStore.setCollapsed(!g.collapsed, forGroup: groupID)
    }

    func linkGroup(_ groupID: String, toSession sessionID: UUID?, sessionTitle: String?) {
        groups = groupStore.linkGroup(groupID, toSession: sessionID?.uuidString, sessionTitle: sessionTitle)
    }

    func ungroup(_ groupID: String) {
        groups = groupStore.ungroup(groupID)
    }

    func closeGroup(_ groupID: String) {
        closeUsingLibrary(.init(action: .closeGroup, id: groupID))
    }

    /// Reopens a saved group's tabs on demand (e.g. after a Chrome/Mac restart).
    func restoreGroup(_ groupID: String) {
        if !isRunning {
            pendingRestoreGroupID = groupID
            startBrowser()
            return
        }
        Task { await performRestoreGroup(groupID) }
    }

    /// `showing` is the saved tab to show (the first one without it); returns the tab it became.
    @discardableResult
    private func performRestoreGroup(_ groupID: String, showing: Int? = nil) async -> String? {
        guard let g = groupStore.loadGroups().first(where: { $0.id == groupID }), !g.savedTabs.isEmpty else { return nil }
        var shown: String?
        let claimed = Set(groupStore.loadGroups().flatMap(\.tabIDs))
        let reusableBlank = tabs.first { !claimed.contains($0.id) && BrowserTabGroupStore.isBlankURL($0.url) }
        var created: [BrowserTabGroupStore.LiveTab] = []
        for (idx, saved) in g.savedTabs.enumerated() {
            if idx == 0, let blank = reusableBlank {
                selectedTabID = blank.id
                await connectToTab(blank)
                _ = try? await sendCDP("Page.navigate", params: ["url": saved.url])
                created.append(.init(id: blank.id, title: saved.title, url: saved.url))
                if idx == showing { shown = blank.id }
            } else if let newID = await createChromeTab(url: saved.url) {
                created.append(.init(id: newID, title: saved.title, url: saved.url))
                if idx == showing { shown = newID }
            }
        }
        guard !created.isEmpty else { return nil }
        groups = groupStore.markRestored(groupID: groupID, createdTabs: created)
        selectedTabID = shown ?? created.first?.id
        try? await Task.sleep(for: .milliseconds(200))
        await refreshTabs(autoConnect: true)
        return shown
    }

    func openSavedSite(_ site: SavedSite, newTab openInNewTab: Bool = false) {
        if openInNewTab || wsTask == nil {
            newTab(url: site.url)
        } else {
            navigate(to: site.url)
        }
    }

    // MARK: - Input Forwarding

    func dispatchMouse(type: String, x: Double, y: Double, button: String = "none", buttons: Int = 0, clickCount: Int = 0, modifiers: Int = 0) {
        var params: [String: Any] = [
            "type": type,
            "x": x,
            "y": y,
            "button": button,
            "buttons": buttons,
            "modifiers": modifiers,
        ]
        if clickCount > 0 { params["clickCount"] = clickCount }
        sendCDPFireAndForget("Input.dispatchMouseEvent", params: params)
    }

    func dispatchWheel(x: Double, y: Double, deltaX: Double, deltaY: Double, modifiers: Int = 0) {
        sendCDPFireAndForget("Input.dispatchMouseEvent", params: [
            "type": "mouseWheel",
            "x": x,
            "y": y,
            "deltaX": deltaX,
            "deltaY": deltaY,
            "modifiers": modifiers,
        ])
    }

    func dispatchKey(type: String, key: String, code: String, windowsVirtualKeyCode: Int, text: String? = nil, modifiers: Int = 0, commands: [String]? = nil) {
        var params: [String: Any] = [
            "type": type,
            "key": key,
            "code": code,
            "windowsVirtualKeyCode": windowsVirtualKeyCode,
            "nativeVirtualKeyCode": windowsVirtualKeyCode,
            "modifiers": modifiers,
        ]
        if let text, !text.isEmpty {
            params["text"] = text
            params["unmodifiedText"] = text
        }
        if let commands, !commands.isEmpty {
            params["commands"] = commands
        }
        sendCDPFireAndForget("Input.dispatchKeyEvent", params: params)
    }

    func insertText(_ text: String) {
        guard !text.isEmpty else { return }
        sendCDPFireAndForget("Input.insertText", params: ["text": text])
    }

    func copySelectionToPasteboard() {
        Task {
            guard let res = try? await sendCDP("Runtime.evaluate", params: [
                "expression": "window.getSelection()?.toString() || ''",
                "returnByValue": true,
            ]),
            let inner = res["result"] as? [String: Any],
            let str = inner["value"] as? String, !str.isEmpty else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(str, forType: .string)
        }
    }

    func selectAllInPage() {
        dispatchKey(type: "keyDown", key: "a", code: "KeyA", windowsVirtualKeyCode: 65, modifiers: 4, commands: ["selectAll"])
        dispatchKey(type: "keyUp", key: "a", code: "KeyA", windowsVirtualKeyCode: 65, modifiers: 4)
    }

    func undoInPage(redo: Bool = false) {
        let cmd = redo ? "redo" : "undo"
        let mods = redo ? (4 | 8) : 4
        dispatchKey(type: "keyDown", key: "z", code: "KeyZ", windowsVirtualKeyCode: 90, modifiers: mods, commands: [cmd])
        dispatchKey(type: "keyUp", key: "z", code: "KeyZ", windowsVirtualKeyCode: 90, modifiers: mods)
    }

    // MARK: - Bundled bin/agent-browser Process Actions

    static func bundledScriptURL() -> URL? {
        if let res = Bundle.main.resourceURL?.appendingPathComponent("bin/agent-browser"),
           FileManager.default.isExecutableFile(atPath: res.path) {
            return res
        }
        let homeBin = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/agent-browser")
        if FileManager.default.isExecutableFile(atPath: homeBin.path) {
            return homeBin
        }
        let cwdBin = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("bin/agent-browser")
        if FileManager.default.isExecutableFile(atPath: cwdBin.path) {
            return cwdBin
        }
        return nil
    }

    func startBrowser(url initialURL: String = "about:blank") {
        guard busyAction == nil else { return }
        let wasActive = NSApp.isActive
        busyAction = "Starting headless Chrome…"
        state = .starting
        Task {
            defer { busyAction = nil }
            do {
                try await runAgentBrowser(arguments: ["open", initialURL])
                if wasActive, !NSApp.isActive {
                    NSApp.activate(ignoringOtherApps: true)
                }
                refreshLocalStatus()
                await refreshTabs(autoConnect: true)
            } catch {
                state = .error(error.localizedDescription)
            }
        }
    }

    /// Escape hatch for Touch ID passkeys or native OS dialogs: switches the same profile to a visible Chrome window.
    func popOutVisible() {
        guard busyAction == nil else { return }
        busyAction = "Opening Chrome window…"
        let target = currentURL.isEmpty ? "about:blank" : currentURL
        tearDownSocket(clearFrame: false)
        Task {
            defer { busyAction = nil }
            do {
                try await runAgentBrowser(arguments: ["show", target])
                refreshLocalStatus()
                await refreshTabs(autoConnect: true)
            } catch {
                state = .error(error.localizedDescription)
            }
        }
    }

    /// Switches a popped-out visible window back to background headless Chrome while keeping cookies, session storage, and the current page.
    func switchBackToHeadless() {
        guard busyAction == nil else { return }
        busyAction = "Switching to headless…"
        let target = currentURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let previousGroupID = selectedTabID.flatMap { group(containing: $0)?.id }
        let args = (!target.isEmpty && !BrowserTabGroupStore.isBlankURL(target))
            ? ["headless", target]
            : ["headless"]
        tearDownSocket(clearFrame: false)
        Task {
            defer { busyAction = nil }
            do {
                try await runAgentBrowser(arguments: args)
                refreshLocalStatus()
                await refreshTabs(autoConnect: true)
                if let previousGroupID,
                   let activeTab = tabs.first(where: { $0.id == selectedTabID }) ?? tabs.first,
                   !BrowserTabGroupStore.isBlankURL(activeTab.url),
                   group(containing: activeTab.id) == nil {
                    assignTab(activeTab, toGroup: previousGroupID)
                }
            } catch {
                state = .error(error.localizedDescription)
            }
        }
    }

    func revealDownloads() {
        try? FileManager.default.createDirectory(at: downloadsDirectoryURL, withIntermediateDirectories: true)
        NSWorkspace.shared.open(downloadsDirectoryURL)
    }

    // MARK: - Login Capture & Save to Secrets

    /// Exposes the captured password only when the user explicitly toggles reveal in the local
    /// Mac save-secret popup. Never logged or transmitted.
    func pendingPasswordForReveal() -> String {
        presentedLogin?.password ?? ""
    }

    func dismissSecretPrompt(neverForSite: Bool = false) {
        if neverForSite, let host = pendingSecretPrompt?.host, !host.isEmpty {
            BrowserCredentialHelper.addNeverSaveHost(host)
        }
        clearPendingCredentials()
    }

    func clearPendingCredentials() {
        loginPromptTask?.cancel()
        loginPromptTask = nil
        stagedLogin = nil
        presentedLogin = nil
        pendingSecretPrompt = nil
    }

    /// Saves the captured login to Chatterbox Secrets (Keychain + Secrets.json), optionally
    /// links it in `AgentBrowser/sites.json`, and authorizes the background service when active.
    func savePendingSecret(
        name: String,
        variable: String,
        username: String,
        note: String,
        projects: [String],
        studios: [UUID],
        updateExistingID: UUID?,
        saveSite: Bool,
        passwordOverride: String? = nil
    ) async throws -> Bool {
        guard let prompt = pendingSecretPrompt else {
            throw NSError(domain: "AgentBrowser", code: -1, userInfo: [NSLocalizedDescriptionKey: "No pending login to save."])
        }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanVar = variable.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !trimmedName.isEmpty else {
            throw NSError(domain: "AgentBrowser", code: -1, userInfo: [NSLocalizedDescriptionKey: "Enter a name for this secret."])
        }
        guard SecretEntry.isValidVariable(cleanVar) else {
            throw NSError(domain: "AgentBrowser", code: -1, userInfo: [NSLocalizedDescriptionKey: "Variable must start with a letter and use only A-Z, 0-9, and _."])
        }
        let secretValue = (passwordOverride?.isEmpty == false ? passwordOverride : presentedLogin?.password) ?? ""
        guard !secretValue.isEmpty else {
            throw NSError(domain: "AgentBrowser", code: -1, userInfo: [NSLocalizedDescriptionKey: "Password is empty."])
        }

        let vault = SecretVault.shared
        try? vault.reload()
        var entry: SecretEntry
        if let updateExistingID, let existing = vault.entries.first(where: { $0.id == updateExistingID }) {
            entry = existing
            entry.name = trimmedName
            entry.variable = cleanVar
            entry.username = username.trimmingCharacters(in: .whitespacesAndNewlines)
            entry.note = note.trimmingCharacters(in: .whitespacesAndNewlines)
            entry.projects = projects
            entry.studios = studios
        } else {
            entry = SecretEntry(
                name: trimmedName,
                variable: cleanVar,
                note: note.trimmingCharacters(in: .whitespacesAndNewlines),
                username: username.trimmingCharacters(in: .whitespacesAndNewlines),
                projects: projects,
                studios: studios
            )
        }

        try vault.save(entry, value: secretValue)

        if saveSite {
            _ = try? BrowserCredentialHelper.upsertSavedSite(
                name: trimmedName,
                originURL: prompt.originURL,
                loginURL: prompt.loginURL,
                secretVariable: cleanVar,
                sitesFileURL: sitesFileURL
            )
            loadSavedSites()
        }

        // Wipe captured password from browser client memory immediately once written to Keychain.
        clearPendingCredentials()

        var daemonAuthorized = true
        if RuntimeClient.usesDaemon {
            _ = try? await RuntimeClient.shared.request("refreshSecrets")
            do {
                let reply = try await RuntimeClient.shared.request(
                    "authorizeSecret",
                    body: ["secretID": .string(entry.id.uuidString)],
                    timeout: .seconds(180)
                )
                daemonAuthorized = reply["authorized"]?.bool == true
            } catch {
                daemonAuthorized = false
            }
        }

        showSavedSecretBanner(
            daemonAuthorized
                ? "Saved \(trimmedName) ($\(cleanVar)) to Chatterbox Secrets"
                : "Saved \(trimmedName) — allow Keychain access in Settings → Secrets for background agents"
        )
        return daemonAuthorized
    }

    /// The same note, without the tick.
    private func showLinkBanner(_ text: String) {
        showSavedSecretBanner(text, good: false)
    }

    private func showSavedSecretBanner(_ text: String, good: Bool = true) {
        savedBannerTask?.cancel()
        savedBannerIsGood = good
        savedSecretBanner = text
        savedBannerTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled, let self else { return }
            self.savedSecretBanner = nil
        }
    }

    private func handleCredentialBindingPayload(_ payload: String) {
        guard let data = payload.data(using: .utf8),
              let event = try? JSONDecoder().decode(BrowserCredentialHelper.CapturedEvent.self, from: data) else {
            return
        }
        let rawURL = event.url ?? currentURL
        let rawHost = event.host ?? URL(string: rawURL)?.host ?? ""
        let host = BrowserCredentialHelper.normalizeHost(rawHost)
        guard !host.isEmpty else { return }
        let slugKey = BrowserCredentialHelper.siteSlug(forHost: host)
        let hostKey = slugKey.isEmpty ? host : slugKey

        let trimmedUser = (event.username ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedUser.isEmpty {
            lastUsernameByHost[hostKey] = trimmedUser
        }

        guard event.kind == "submit" else { return }
        guard !BrowserCredentialHelper.isNeverSaveHost(host) else { return }
        guard let password = event.password, password.count >= 4 else { return }

        let resolvedUsername = trimmedUser.isEmpty ? (lastUsernameByHost[hostKey] ?? "") : trimmedUser
        let capture = BrowserCredentialHelper.StagedCapture(
            host: host,
            originURL: BrowserCredentialHelper.originURL(from: rawURL),
            loginURL: rawURL,
            pageTitle: (event.title?.isEmpty == false ? event.title! : currentTitle),
            username: resolvedUsername,
            password: password
        )
        stagedLogin = capture
        scheduleStagedLoginPromotion(delayMilliseconds: 1400)
    }

    private func handleNavigationForStagedLogin(url: String) {
        guard let staged = stagedLogin else { return }
        guard !BrowserTabGroupStore.isBlankURL(url) else { return }
        let nextURL = URL(string: url)
        let stagedURL = URL(string: staged.loginURL)
        let changed = nextURL?.host != stagedURL?.host || nextURL?.path != stagedURL?.path
        if changed {
            scheduleStagedLoginPromotion(delayMilliseconds: 350)
        }
    }

    private func scheduleStagedLoginPromotion(delayMilliseconds: Int) {
        loginPromptTask?.cancel()
        loginPromptTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(delayMilliseconds))
            guard !Task.isCancelled, let self else { return }
            self.promoteStagedLogin()
        }
    }

    private func promoteStagedLogin() {
        loginPromptTask = nil
        guard let capture = stagedLogin else { return }
        stagedLogin = nil
        guard !BrowserCredentialHelper.isNeverSaveHost(capture.host) else { return }
        guard let prompt = SecretVault.shared.pendingBrowserLogin(for: capture, sitesFileURL: sitesFileURL) else {
            // Identical password is already saved in Chatterbox Secrets.
            return
        }
        presentedLogin = capture
        pendingSecretPrompt = prompt
    }

    private func runAgentBrowser(arguments: [String]) async throws {
        guard let script = Self.bundledScriptURL() else {
            throw NSError(domain: "AgentBrowser", code: -1, userInfo: [NSLocalizedDescriptionKey: "Couldn't find bundled agent-browser script."])
        }
        let dataDir = Flavor.current.dataDirectory.path
        try await Task.detached(priority: .userInitiated) {
            let proc = Process()
            proc.executableURL = script
            proc.arguments = arguments
            var env = ProcessInfo.processInfo.environment
            if env["CHATTERBOX_DATA_DIR"] == nil { env["CHATTERBOX_DATA_DIR"] = dataDir }
            env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + (env["PATH"] ?? "/usr/bin:/bin")
            proc.environment = env
            let errPipe = Pipe()
            proc.standardOutput = Pipe()
            proc.standardError = errPipe
            try proc.run()
            proc.waitUntilExit()
            if proc.terminationStatus != 0 {
                let errText = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? "Exit code \(proc.terminationStatus)"
                throw NSError(domain: "AgentBrowser", code: Int(proc.terminationStatus), userInfo: [NSLocalizedDescriptionKey: errText])
            }
        }.value
    }
}
