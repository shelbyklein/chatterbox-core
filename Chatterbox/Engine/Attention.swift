import AppKit
import UserNotifications

/// Tells you when a chat needs you while you're looking elsewhere: an approval or question
/// is waiting, or a reply finished. Also keeps the Dock badge and the sidebar's unread dots.
@MainActor
@Observable
final class Attention: NSObject, UNUserNotificationCenterDelegate {
    static let shared = Attention()

    /// Chats with a finished reply you haven't looked at yet.
    private(set) var unread: Set<UUID> = Set((AppPreferences.defaults.stringArray(forKey: "macUnreadFinishedChats") ?? []).compactMap(UUID.init(uuidString:))) {
        didSet { AppPreferences.defaults.set(unread.map(\.uuidString).sorted(), forKey: "macUnreadFinishedChats") }
    }

    /// Cached 3-bool menu bar status, updated via coalesced observation tracking so
    /// streaming text deltas don't re-evaluate `MenuBarLabel.body` or sort sessions.
    struct MenuBarState: Equatable {
        var waiting = false
        var replies = false
        var working = false
    }

    private(set) var menuBarState = MenuBarState()
    @ObservationIgnored private weak var menuBarModel: AppModel?
    @ObservationIgnored private var menuBarTrackTask: Task<Void, Never>?
    @ObservationIgnored private var lastMenuBarTrackAt: ContinuousClock.Instant?

    @ObservationIgnored private weak var model: AppModel?
    @ObservationIgnored private var wasRunning: [UUID: Bool] = [:]
    @ObservationIgnored private var notified: Set<UUID> = []
    @ObservationIgnored private var lastSeenAt: [UUID: Date] = [:]
    @ObservationIgnored private var syncedSeenActivity: [UUID: Date] = [:]
    @ObservationIgnored private var authorized = false
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    private static let approvalCategory = "approval"

    private var defaults: UserDefaults { .standard }
    private var notifyReplies: Bool { defaults.object(forKey: "notifyReplies") as? Bool ?? true }
    private var notifyNeeds: Bool { defaults.object(forKey: "notifyNeeds") as? Bool ?? true }
    private var playSound: Bool { defaults.object(forKey: "notifySound") as? Bool ?? true }
    private var showBadge: Bool { defaults.object(forKey: "notifyBadge") as? Bool ?? true }

    /// Sets up the notification center once; called when the app starts.
    func start(model: AppModel) {
        trackMenuBar(in: model)
        guard self.model == nil else { return }
        self.model = model
        // Notifications need a real app bundle; test harnesses run without one.
        guard Bundle.main.bundleIdentifier != nil else { return }
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        registerCategories()
        center.requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
            Task { @MainActor in self.authorized = granted }
        }
        // Coming back to the window clears the current chat's unread mark.
        observers.append(NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                if let session = self.model?.selected, self.isWatching(session) { self.markSeen(session.id) }
            }
        })
        for session in model.sessions { wasRunning[session.id] = session.isRunning; notified.formUnion(pendingItems(session).map(\.id)) }
        refreshBadge()
    }

    /// The buttons notifications offer: Allow and Deny on approvals.
    func registerCategories() {
        guard Bundle.main.bundleIdentifier != nil else { return }
        let allow = UNNotificationAction(identifier: "allow", title: "Allow")
        let deny = UNNotificationAction(identifier: "deny", title: "Deny", options: [.destructive])
        var categories:Set<UNNotificationCategory>=[UNNotificationCategory(identifier:Self.approvalCategory,actions:[allow,deny],intentIdentifiers:[])]
        UNUserNotificationCenter.current().setNotificationCategories(categories)
    }

    /// You're watching a chat when Chatterbox is frontmost and that chat is open.
    func isWatching(_ session: ChatSession) -> Bool {
        return NSApp.isActive && model?.selectedID == session.id
            && model?.showingHome != true && model?.showingSettings != true
            && model?.showingAutomations != true && model?.showingCommandCenter != true
    }

    func markSeen(_ id: UUID?, syncToRuntime: Bool = true, at date: Date = Date()) {
        guard let id else { return }
        if let prev = lastSeenAt[id] { lastSeenAt[id] = max(prev, date) } else { lastSeenAt[id] = date }
        let removed = unread.remove(id) != nil
        if removed {
            clearReplyNotifications(for: id)
            refreshBadge()
        }
        if syncToRuntime, RuntimeClient.usesDaemon {
            let activity = model?.sessions.first(where: { $0.id == id })?.record.updatedAt
            if removed || syncedSeenActivity[id] != activity {
                syncedSeenActivity[id] = activity
                RuntimeClient.shared.command("markSeen", body: ["chatID": .string(id.uuidString)])
            }
        }
    }

    /// Clears unread marks for chats that were already viewed elsewhere (e.g. on mobile while
    /// this Mac app was asleep or closed).
    func reconcileSeen(_ seenByChat: [String: Date], in model: AppModel) {
        var changed = false
        for (rawID, seenAt) in seenByChat {
            guard let id = UUID(uuidString: rawID) else { continue }
            if let prev = lastSeenAt[id] { lastSeenAt[id] = max(prev, seenAt) } else { lastSeenAt[id] = seenAt }
            guard unread.contains(id), let session = model.sessions.first(where: { $0.id == id }) else { continue }
            let latestReply = session.record.turnCompletions?.last?.endedAt ?? session.record.updatedAt
            if seenAt >= latestReply {
                unread.remove(id)
                clearReplyNotifications(for: id)
                changed = true
            }
        }
        if changed { refreshBadge() }
    }

    /// Removes delivered "reply finished" banners for a chat once viewed (leaves approval/question banners).
    private func clearReplyNotifications(for id: UUID) {
        guard Bundle.main.bundleIdentifier != nil else { return }
        let threadID = id.uuidString
        let center = UNUserNotificationCenter.current()
        center.getDeliveredNotifications { delivered in
            let ids = delivered.compactMap { note -> String? in
                let info = note.request.content.userInfo
                guard (info["session"] as? String) == threadID, (info["item"] as? String)?.isEmpty == true else { return nil }
                return note.request.identifier
            }
            if !ids.isEmpty { center.removeDeliveredNotifications(withIdentifiers: ids) }
        }
    }

    func finishedChats(in model: AppModel) -> [ChatSession] {
        model.sessions.filter { unread.contains($0.id) && !$0.isRunning && $0.record.archivedAt == nil }
            .sorted { $0.record.updatedAt == $1.record.updatedAt ? $0.id.uuidString < $1.id.uuidString : $0.record.updatedAt > $1.record.updatedAt }
    }

    func workingChats(in model: AppModel) -> [ChatSession] {
        model.sessions.filter { $0.isRunning && $0.record.archivedAt == nil }
            .sorted { $0.record.updatedAt == $1.record.updatedAt ? $0.id.uuidString < $1.id.uuidString : $0.record.updatedAt > $1.record.updatedAt }
    }

    /// Activity (the sidebar strip, the bell, the menu bar) leaves work threads out: their
    /// front thread's Work strip and the Desk show them, and the front thread shows here when
    /// it replies or works. One waiting on you shows as its front thread's row (workNeedingYou).
    func activityFinished(in model: AppModel) -> [ChatSession] { finishedChats(in: model).filter { $0.record.workOf == nil || model.isAgentWork($0) } }
    func activityWorking(in model: AppModel) -> [ChatSession] { workingChats(in: model).filter { $0.record.workOf == nil || model.isAgentWork($0) } }

    /// Early-exit checks for the menu bar icon (no sorting or array allocation).
    func hasActivityFinished(in model: AppModel) -> Bool {
        model.sessions.contains {
            unread.contains($0.id) && !$0.isRunning && $0.record.archivedAt == nil
                && ($0.record.workOf == nil || model.isAgentWork($0))
        }
    }

    func hasActivityWorking(in model: AppModel) -> Bool {
        model.sessions.contains {
            $0.isRunning && $0.record.archivedAt == nil
                && ($0.record.workOf == nil || model.isAgentWork($0))
        }
    }

    /// Ensures coalesced observation tracking for `MenuBarLabel` is active for `model`.
    func trackMenuBar(in model: AppModel) {
        guard menuBarModel !== model else { return }
        menuBarModel = model
        menuBarTrackTask?.cancel()
        menuBarTrackTask = nil
        trackMenuBarState()
    }

    /// Reads the cached menu bar flags without registering per-token `session.items`
    /// observation inside `MenuBarLabel.body`.
    func currentMenuBarState(for model: AppModel) -> MenuBarState {
        if menuBarModel !== model {
            Task { @MainActor [weak self, weak model] in
                guard let self, let model else { return }
                self.trackMenuBar(in: model)
            }
        }
        return menuBarState
    }

    private func trackMenuBarState() {
        guard let model = menuBarModel else { return }
        lastMenuBarTrackAt = .now
        withObservationTracking {
            let next = MenuBarState(
                waiting: model.activeSessions.contains { $0.isWaitingOnYou },
                replies: hasActivityFinished(in: model),
                working: hasActivityWorking(in: model)
            )
            if menuBarState != next { menuBarState = next }
        } onChange: { [weak self] in
            Task { @MainActor in self?.scheduleMenuBarTrack() }
        }
    }

    private func scheduleMenuBarTrack() {
        guard menuBarTrackTask == nil else { return }
        let elapsed = lastMenuBarTrackAt.map { $0.duration(to: .now) } ?? .milliseconds(200)
        let delay = elapsed >= .milliseconds(200) ? Duration.zero : (.milliseconds(200) - elapsed)
        menuBarTrackTask = Task { @MainActor [weak self] in
            if delay > .zero { try? await Task.sleep(for: delay) }
            guard let self, !Task.isCancelled else { return }
            self.menuBarTrackTask = nil
            self.trackMenuBarState()
        }
    }
    /// Work threads waiting on you (an approval or a question), newest first.
    func workNeedingYou(in model: AppModel) -> [ChatSession] {
        model.activeSessions.filter { $0.record.workOf != nil && !model.isAgentWork($0) && $0.isWaitingOnYou }.sorted { $0.record.updatedAt > $1.record.updatedAt }
    }

    /// Idle sessions that still have queued prompts waiting to be sent (never counted as working).
    func activityQueued(in model: AppModel) -> [ChatSession] {
        model.activeSessions.filter {
            ($0.record.workOf == nil || model.isAgentWork($0)) && !$0.isRunning && !$0.isWaitingOnYou && !$0.queuedItems.isEmpty
        }
        .sorted { $0.record.updatedAt > $1.record.updatedAt }
    }

    struct ViewCounts: Equatable {
        var activity = 0
        var projects = 0
        var studios = 0
        var hubs = 0
        var chats = 0
        var agents = 0
    }

    /// Waiting on you, or a reply you haven't seen: what the toolbar's view badges count.
    func needsAttention(_ session: ChatSession) -> Bool {
        !pendingItems(session).isEmpty || (unread.contains(session.id) && !session.isRunning)
    }

    /// A session counts once even if it has both an unread reply and a pending question.
    func viewCounts(in model: AppModel) -> ViewCounts {
        var counts = ViewCounts()
        for session in model.sessions where session.record.archivedAt == nil {
            guard needsAttention(session) else { continue }
            counts.activity += 1
            if session.record.agentID != nil { counts.agents += 1 }
            else if session.record.studioID != nil { counts.studios += 1 }
            else if session.record.hubID != nil { counts.hubs += 1 }
            else if session.record.projectFolder != nil { counts.projects += 1 }
            else { counts.chats += 1 }
        }
        return counts
    }

    /// Chats active in the last `hours`, newest first, apart from those already listed as
    /// working or with an unseen reply: a quick way back to what you're in the middle of.
    func recentChats(in model: AppModel, hours: Double = 12) -> [ChatSession] {
        let since = Date().addingTimeInterval(-hours * 3600)
        return model.sessions.filter { $0.lastActivity >= since && !$0.isRunning && $0.record.archivedAt == nil && !unread.contains($0.id) }
            .sorted { $0.lastActivity > $1.lastActivity }
    }

    @discardableResult func openRecentChat(_ id: UUID, in model: AppModel) -> Bool {
        guard let session = model.sessions.first(where: { $0.id == id && $0.record.archivedAt == nil }) else { return false }
        openActivityChat(session, in: model)
        return true
    }

    @discardableResult func openWorkingChat(_ id: UUID, in model: AppModel) -> Bool {
        guard let session = workingChats(in: model).first(where: { $0.id == id }) else { return false }
        openActivityChat(session, in: model)
        return true
    }

    @discardableResult func openFinishedChat(_ id: UUID, in model: AppModel) -> Bool {
        guard let session = finishedChats(in: model).first(where: { $0.id == id }) else { return false }
        openActivityChat(session, in: model)
        return true
    }

    private func openActivityChat(_ session: ChatSession, in model: AppModel) {
        model.showingSettings = false
        model.showingHome = false
        model.showingCommandCenter = false
        model.showingAutomations = false
        model.showingArchive = false
        if !model.showingActivity {
            model.showingAgentsSidebar = session.record.agentID != nil
            model.showingChatsSidebar = session.record.agentID == nil && session.record.projectFolder == nil && session.record.studioID == nil
        }
        model.selectedID = session.id
        markSeen(session.id)
    }

    /// Chats waiting on you or with news, for the Dock badge. Archived chats don't count:
    /// sidequests archive themselves once they've reported back.
    var attentionCount: Int {
        (model?.sessions ?? []).filter { $0.record.archivedAt == nil && needsAttention($0) }.count
    }

    private func pendingItems(_ session: ChatSession) -> [DisplayItem] {
        session.pendingRequests
    }

    /// Called on every change to a chat: notices new requests and finished turns.
    func update(_ session: ChatSession, model: AppModel, updatesBadge: Bool = true) {
        if self.model == nil { start(model: model) }
        let watching = isWatching(session)

        for item in pendingItems(session) where !notified.contains(item.id) {
            notified.insert(item.id)
            let need = item.questions?.first?.question ?? item.text
            if !RuntimeClient.usesDaemon {MobilePush.shared.post(title: title(for: session), body: need, chat: session.id, kind: "needs")}
            if !watching, notifyNeeds { notifyNeed(item, in: session) }
        }

        let running = session.isRunning
        let finished = wasRunning[session.id] == true && !running
        wasRunning[session.id] = running
        if finished, session.skipFinishedAlert {
            session.skipFinishedAlert = false
        } else if finished {
            let reply = session.listSummary?.reply ?? session.items.last { $0.kind == .assistant && $0.phase == .final }?.text ?? "Reply finished."
            if !RuntimeClient.usesDaemon {
                CompanionServer.prewarmThumbnails(for: session)
                let media = CompanionMapper.latestReplyPushMedia(for: session)
                MobilePush.shared.post(title: title(for: session), body: reply, chat: session.id, kind: "replies", media: media.isEmpty ? nil : media)
            }
            let alreadySeen = lastSeenAt[session.id].map { $0 >= (session.record.turnCompletions?.last?.endedAt ?? session.record.updatedAt) } ?? false
            if watching || alreadySeen {
                unread.remove(session.id)
                if watching { markSeen(session.id) }
            } else {
                unread.insert(session.id)
                if notifyReplies { notifyFinished(session) }
            }
        }
        if updatesBadge { refreshBadge() }
        MacActivityDismissals.shared.reconcile(session)
    }

    func refreshBadge() {
        // An archived chat's unread mark would never clear, so drop it.
        let archived = Set((model?.sessions ?? []).filter { $0.record.archivedAt != nil }.map(\.id))
        if !unread.isDisjoint(with: archived) { unread.subtract(archived) }
        let count = attentionCount
        NSApp.dockTile.badgeLabel = showBadge && count > 0 ? "\(count)" : nil
    }

    // MARK: - Posting

    private func title(for session: ChatSession) -> String {
        session.record.projectFolder != nil ? "\(session.projectName) \u{00B7} \(session.record.backend.label)" : session.title
    }

    private func notifyNeed(_ item: DisplayItem, in session: ChatSession) {
        let content = UNMutableNotificationContent()
        content.title = title(for: session)
        switch item.kind {
        case .questions:
            let count = item.questions?.count ?? 0
            content.subtitle = "\(session.record.backend.label) has \(count == 1 ? "a question" : "\(count) questions") for you"
            content.body = item.questions?.first?.question ?? ""
        default:
            content.subtitle = item.text
            content.body = String((item.detail ?? "").prefix(200))
            // Plan approvals need a choice of how to build, so they open the chat instead.
            if item.approvalStyle == nil { content.categoryIdentifier = Self.approvalCategory }
        }
        post(content, session: session, item: item.id)
    }

    private func notifyFinished(_ session: ChatSession) {
        let content = UNMutableNotificationContent()
        content.title = title(for: session)
        let notice = session.listSummary?.lastNotice ?? session.items.last.flatMap { $0.kind == .notice ? $0.text : nil }
        if let notice, notice.hasPrefix("Claude Code reported") || notice.contains("stopped unexpectedly") {
            content.subtitle = "Something went wrong"
            content.body = notice
        } else {
            let reply = session.listSummary?.reply ?? session.items.last { $0.kind == .assistant && $0.phase == .final }?.text ?? ""
            content.subtitle = "\(session.record.backend.label) finished"
            content.body = String(reply.replacingOccurrences(of: "\n", with: " ").prefix(180))
        }
        post(content, session: session, item: nil)
    }

    /// A provider's usage limit at 50%, 20% or 5% left (from the service). Not tied to a chat.
    func notifyUsage(title: String, body: String) {
        guard authorized, Bundle.main.bundleIdentifier != nil else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        if playSound { content.sound = .default }
        content.threadIdentifier = "usage"
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "usage-" + UUID().uuidString, content: content, trigger: nil))
    }

    private func post(_ content: UNMutableNotificationContent, session: ChatSession, item: UUID?) {
        guard authorized, Bundle.main.bundleIdentifier != nil else { return }
        if playSound { content.sound = .default }
        content.threadIdentifier = session.id.uuidString
        content.userInfo = ["session": session.id.uuidString, "item": item?.uuidString ?? ""]
        let request = UNNotificationRequest(identifier: item?.uuidString ?? UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    // MARK: - Responses

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        // Shown as a banner even when Chatterbox is frontmost but a different chat is open.
        completionHandler([.banner, .sound])
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let info = response.notification.request.content.userInfo
        let sessionID = (info["session"] as? String).flatMap(UUID.init(uuidString:))
        let itemID = (info["item"] as? String).flatMap(UUID.init(uuidString:))
        let action = response.actionIdentifier
        Task { @MainActor in
            defer { completionHandler() }
            guard let model = self.model, let sessionID, let session = model.sessions.first(where: { $0.id == sessionID }) else { return }
            switch action {
            case "allow", "deny":
                if let itemID { session.resolveApproval(itemID, action == "allow" ? .approved : .denied) }
            default:
                // Clicking the notification: bring the chat forward.
                if session.record.archivedAt != nil { model.unarchive(session) }
                model.selectedID = sessionID
                NSApp.activate(ignoringOtherApps: true)
                self.markSeen(sessionID)
            }
            self.refreshBadge()
        }
    }
}
