import Foundation
import Network
import Observation
import Security
import UIKit
import UniformTypeIdentifiers

struct MobileError: LocalizedError {
    var message: String
    /// The Mac's HTTP status when it answered with an error it didn't explain (a 404 then
    /// means a route this Mac doesn't have yet).
    var status: Int? = nil
    /// True when the Mac couldn't be reached at all (offline, Tailscale off, timeout),
    /// as opposed to an HTTP error answered by Chatterbox itself.
    var isUnreachable: Bool = false
    var errorDescription: String? { message }
}

/// A prompt submitted on mobile while the Mac was unreachable, saved on-device and added
/// to the session's real Queue (`queue: true`) automatically once the Mac answers again.
struct OfflineQueuedMessage: Identifiable, Codable {
    var id: UUID = UUID()
    let chatID: UUID
    var text: String
    var images: [Companion.Upload]
    var createdAt: Date = Date()
    var lastError: String? = nil
}

/// One store per paired Mac. A late reply, upload or queued draft always belongs
/// to the store that started it, even after the visible workspace changes.
@MainActor
@Observable
final class MobileHosts {
    private static let savedKey = "pairedMacIDs"
    private static let selectedKey = "selectedMacID"
    private(set) var stores: [MobileStore]
    private(set) var active: MobileStore
    var chatComputerFilter = ""
    /// The paired Mac whose Agent Browser full-screen cover is currently open.
    /// Tracked on `MobileHosts` so opening Agent Browser from any Mac's thread
    /// (for example, a Mac Studio agent while MacBook is `active`) presents that Mac's browser.
    struct AgentBrowserPresentation: Identifiable {
        let id: String
        let store: MobileStore
    }
    private(set) var agentBrowserStore: MobileStore?
    var agentBrowserPresentation: AgentBrowserPresentation? {
        if let target = agentBrowserStore, target.showingAgentBrowser, target.isPaired {
            return AgentBrowserPresentation(id: target.computerKey, store: target)
        }
        if let target = stores.first(where: { $0.showingAgentBrowser && $0.isPaired }) {
            return AgentBrowserPresentation(id: target.computerKey, store: target)
        }
        return nil
    }
    func presentAgentBrowser(on target: MobileStore) {
        for s in stores where s !== target && s.showingAgentBrowser {
            s.showingAgentBrowser = false
        }
        agentBrowserStore = target
    }
    func dismissAgentBrowser() {
        agentBrowserStore = nil
        for s in stores where s.showingAgentBrowser {
            s.showingAgentBrowser = false
        }
    }
    struct DeskRevealRequest: Equatable {
        let token = UUID()
        let chatID: UUID
    }

    var pendingDeskReveal: DeskRevealRequest?
    var primary: MobileStore? { stores.first { $0.hostID == nil && $0.isPaired } }
    var paired: [MobileStore] { stores.filter(\.isPaired) }
    var visiblePaired: [MobileStore] {
        guard paired.count > 1, !chatComputerFilter.isEmpty else { return paired }
        let matched = paired.filter { $0.computerKey == chatComputerFilter }
        return matched.isEmpty ? paired : matched
    }

    /// The single authoritative Desk host when multiple Macs are paired: prefers Mac Studio,
    /// falling back to whichever paired Mac has Desk agents/tasks, else the active store.
    var deskHost: MobileStore {
        guard paired.count > 1 else { return active }
        if let studio = paired.first(where: {
            $0.defaultComputerLabel.localizedCaseInsensitiveContains("studio")
                || $0.computerLabel.localizedCaseInsensitiveContains("studio")
        }) {
            return studio
        }
        if let populated = paired.first(where: { mac in
            guard let desk = mac.latestDesk else { return false }
            return !(desk.agents ?? []).isEmpty || !desk.incoming.isEmpty || !(desk.linked ?? []).isEmpty
        }) {
            return populated
        }
        return active
    }

    /// Keep every paired Mac connected and up to date simultaneously.
    func refreshAll(force: Bool = false) async {
        let targets = paired
        guard !targets.isEmpty else { return }
        await withTaskGroup(of: Void.self) { group in
            for mac in targets {
                group.addTask { @MainActor in
                    await mac.loadChats(force: force)
                }
            }
        }
    }

    /// Fetch the latest Desk snapshot from every paired Mac in parallel.
    func refreshDesks() async {
        let targets = paired
        guard !targets.isEmpty else { return }
        await withTaskGroup(of: Void.self) { group in
            for mac in targets {
                group.addTask { @MainActor in
                    _ = try? await mac.desk()
                }
            }
        }
    }

    func hostOwning(chatID: UUID, preferring preferred: MobileStore? = nil) -> MobileStore? {
        if let preferred, preferred.directoryChats.contains(where: { $0.id == chatID }) { return preferred }
        if active.directoryChats.contains(where: { $0.id == chatID }) { return active }
        return paired.first { $0.directoryChats.contains(where: { $0.id == chatID }) }
    }

    init() {
        let defaults = AppPreferences.defaults
        let first = MobileStore()
        var restored = [first]
        #if CHATTERBOX_RELAY
        let ids = defaults.stringArray(forKey: Self.savedKey) ?? []
        for id in ids.compactMap(UUID.init(uuidString:)) where !restored.contains(where: { $0.hostID == id }) {
            restored.append(MobileStore(hostID: id))
        }
        #endif
        let selected = defaults.string(forKey: Self.selectedKey)
        stores = restored
        active = restored.first { $0.isPaired && $0.hostID?.uuidString == selected }
            ?? restored.first(where: \.isPaired) ?? first
        for store in restored { store.hosts = self }
    }

    func select(_ store: MobileStore) {
        guard store !== active, store.isPaired, stores.contains(where: { $0 === store }) else { return }
        activate(store)
    }

    private func activate(_ store: MobileStore) {
        MobileRail.shared.clearWorkspace()
        MobilePushNotifications.shared.readingChat = nil
        active = store
        AppPreferences.defaults.set(store.hostID?.uuidString, forKey: Self.selectedKey)
    }

    private func saveIDs() {
        AppPreferences.defaults.set(stores.compactMap { $0.hostID?.uuidString }, forKey: Self.savedKey)
    }

    func removed(_ store: MobileStore) {
        if agentBrowserStore === store { agentBrowserStore = nil }
        chatComputerFilter = ""
        stores.removeAll { $0 === store }
        saveIDs()
        guard active === store else { return }
        if let other = paired.first { activate(other); return }
        let fresh = MobileStore()
        fresh.hosts = self
        stores.removeAll { $0.hostID == nil }
        stores.insert(fresh, at: 0)
        activate(fresh)
    }

    #if CHATTERBOX_RELAY
    private var adding = false

    func add(_ code: String) async throws {
        guard !adding else { throw MobileError(message: "Another pairing is in progress.") }
        adding = true
        defer { adding = false }
        let candidate = MobileStore(hostID: UUID())
        candidate.hosts = self
        try await candidate.pairEncrypted(code)
        stores.append(candidate)
        saveIDs()
        select(candidate)
    }
    #endif
}

/// The connection to Chatterbox on the Mac: where it is, the token from pairing, and the
/// calls the app makes. It tries the address that last worked first, then the others (the
/// home network, Tailscale), so it keeps working when the phone leaves the house.
@MainActor
@Observable
final class MobileStore {
    @ObservationIgnored weak var hosts: MobileHosts?
    let chatExpansion = MobileFamilyExpansion()
    let hostID: UUID?
    let transcripts: MobileTranscriptCache
    let imageCache: MobileImageCache
    let seenReplies: MobileSeenReplies
    let dismissals: MobileActivityDismissals
    var pendingChat: UUID?
    /// When `pendingChat` belongs to a specific paired Mac (e.g. Chatterbox on Mac Studio),
    /// keeps the owning host's `computerKey` so navigation opens it on the right store.
    var pendingChatOwnerKey: String?
    var pendingDeskReveal: MobileHosts.DeskRevealRequest?

    var activeDeskReveal: MobileHosts.DeskRevealRequest? {
        hosts?.pendingDeskReveal ?? pendingDeskReveal
    }

    /// True when this thread currently has a card on the Desk (either on this Mac or the unified Desk host).
    func hasDeskCard(for chat: Companion.ChatSummary) -> Bool {
        if let raw = chat.deskStatus, Companion.DeskCardStatus(rawValue: raw) != nil {
            return true
        }
        let desk = (hosts?.deskHost ?? self).latestDesk ?? latestDesk
        guard let desk else { return false }
        if desk.needsYou.contains(where: { $0.chatID == chat.id }) { return true }
        if desk.working.contains(where: { $0.id == chat.id }) { return true }
        if (desk.ready ?? []).contains(where: { $0.id == chat.id }) { return true }
        if (desk.onHold ?? []).contains(where: { $0.chatID == chat.id }) { return true }
        if (desk.done ?? []).contains(where: { $0.id == chat.id }) { return true }
        if (desk.linked ?? []).contains(where: { $0.chatID == chat.id }) { return true }
        return false
    }

    /// Opens the Desk tab, switches to this thread's column, scrolls to its card, and highlights it.
    func revealOnDesk(chatID: UUID) {
        let request = MobileHosts.DeskRevealRequest(chatID: chatID)
        if let hosts {
            hosts.pendingDeskReveal = request
            hosts.deskHost.pendingDeskReveal = request
        } else {
            pendingDeskReveal = request
        }
    }

    func clearDeskReveal(_ token: UUID) {
        if hosts?.pendingDeskReveal?.token == token {
            hosts?.pendingDeskReveal = nil
        }
        if hosts?.deskHost.pendingDeskReveal?.token == token {
            hosts?.deskHost.pendingDeskReveal = nil
        }
        if pendingDeskReveal?.token == token {
            pendingDeskReveal = nil
        }
    }
    #if CHATTERBOX_RELAY
    private let keychain: DevKeychain
    private var authority: Data?
    #endif

    func scoped(_ key: String) -> String {
        hostID.map { key + "." + $0.uuidString } ?? key
    }

    struct Connection: Codable {
        var macName: String
        /// Addresses to try, most recently working first.
        var hosts: [String]
    }

    struct TabWaitingCounts: Equatable, Sendable {
        var activity = 0
        var hubs = 0
        var chats = 0
        var all = 0
        var projects = 0
        var agents = 0

        static func compute(from list: Companion.ChatList?) -> TabWaitingCounts {
            var counts = TabWaitingCounts()
            for group in list?.groups ?? [] {
                let n = group.chats.reduce(0) { $0 + ($1.isWaitingOnYou ? 1 : 0) }
                guard n > 0 else { continue }
                if group.kind != .projects && group.kind != .agents { counts.activity += n }
                if group.kind != .agents { counts.all += n }
                switch group.kind {
                case .projects: counts.projects += n
                case .studio: counts.hubs += n
                case .agents: counts.agents += n
                case .chats: counts.chats += n
                }
            }
            return counts
        }
    }

    private(set) var connection: Connection?
    private(set) var chatListRevision = 0
    private(set) var waitingCounts = TabWaitingCounts()
    @ObservationIgnored private var chatSummaryByID: [UUID: Companion.ChatSummary] = [:]
    private(set) var chatList: Companion.ChatList? {
        didSet {
            chatListRevision &+= 1
            var byID: [UUID: Companion.ChatSummary] = [:]
            for group in chatList?.groups ?? [] {
                for chat in group.chats where byID[chat.id] == nil {
                    byID[chat.id] = chat
                }
            }
            chatSummaryByID = byID
            let nextWaiting = TabWaitingCounts.compute(from: chatList)
            if nextWaiting != waitingCounts { waitingCounts = nextWaiting }
            // Widget and notification links carry no host ID. Keep them on the original Mac.
            if hostID == nil { MobileWidgetSync.update(chatList, macName: connection?.macName ?? "") }
        }
    }

    func chatSummary(_ id: UUID) -> Companion.ChatSummary? {
        _ = chatListRevision
        return chatSummaryByID[id]
    }
    private(set) var hubList: Companion.HubList?
    private(set) var skills: [Companion.SkillSummary] = []
    @ObservationIgnored private var hubsRefresh: Task<Void, Never>?
    /// Why the last call failed, shown until one works again.
    private(set) var problem: String?
    /// Cached sessions stay visible while the first live list is on its way.
    private(set) var hasRefreshedChats = false
    /// When the Mac last answered with the session list (kept across launches): what a cached
    /// list is as of, while the Mac can't be reached.
    private(set) var chatsUpdatedAt: Date?
    /// The Mac didn't answer the last call: what's shown is as of `chatsUpdatedAt`, so nothing
    /// shows as running live (no spinners).
    var isStale: Bool { problem != nil }
    @ObservationIgnored private var listRefresh: Task<Void, Never>?
    @ObservationIgnored private var listRefreshID = UUID()
    @ObservationIgnored private var listRefreshForced = false
    @ObservationIgnored private var pairingID = UUID()
    @ObservationIgnored private var widgetUsageTask: Task<Void, Never>?
    @ObservationIgnored private var widgetUsageChecked = Date.distantPast
    @ObservationIgnored private var token: String?
    #if CHATTERBOX_RELAY
    @ObservationIgnored private var secureSession: URLSession?
    private var companionSession: URLSession { secureSession ?? .shared }
    private(set) var encryptedConnection = false
    private(set) var relayOnly = false
    private(set) var internetOnly = false
    var hasInternetRelay: Bool { connection?.hosts.contains { InternetRelay.host($0) != nil } ?? false }
    private(set) var activeRoute: String?
    @ObservationIgnored private var lastWasCellular = false
    private var pairingInProgress = false

    func selectRelay(_ value: Bool, internet: Bool = false) {
        relayOnly = value && !internet
        internetOnly = value && internet && hasInternetRelay
        activeRoute = nil
        lastAnswered = nil
        Task { await loadChats(force: true) }
    }
    #else
    private var companionSession: URLSession { .shared }
    #endif

    private func routes(_ connection: Connection) -> [String] {
        #if CHATTERBOX_RELAY
        if internetOnly { return connection.hosts.filter { InternetRelay.host($0) != nil } }
        if relayOnly { return connection.hosts.filter { $0.hasPrefix(DevRoute.prefix) } }
        if encryptedConnection, let remote = connection.hosts.first(where: { InternetRelay.host($0) != nil }) {
            let local = connection.hosts.filter { $0 != remote }
            let cellular = RelayNetwork.shared.cellular
            if lastWasCellular != cellular {
                lastWasCellular = cellular
                lastAnswered = nil
            }
            if cellular { return [remote] + local }
            if lastAnswered?.host != remote || Date().timeIntervalSince(lastAnswered?.at ?? .distantPast) > 20 {
                return local + [remote]
            }
        }
        #endif
        return connection.hosts
    }

    /// Persisted text per chat. The shared composer writes this synchronously while typing
    /// and when a submitted draft is consumed, before any network suspension.
    @ObservationIgnored private(set) var drafts: [UUID: String] = [:]
    /// Images waiting to go with each chat's next message.
    @ObservationIgnored var pendingImages: [UUID: [PendingImage]] = [:]
    /// Prompts submitted while disconnected, persisted on-device and pushed into the Mac's queue on reconnect.
    private(set) var offlineQueue: [OfflineQueuedMessage] = []
    private(set) var flushingOfflineQueue = false
    /// Notify the open thread after sync without retaining a full transcript in the store.
    private(set) var offlineFlushed: (chatID: UUID, seq: Int)?

    @ObservationIgnored private var composers: [UUID: MobileComposerDraft<PendingImage>] = [:]
    @ObservationIgnored private var draftSaveTask: Task<Void, Never>?
    /// Prompts waiting out the send-delay countdown, shown at 50% opacity in their chat.
    struct MobileDelayedPrompt: Identifiable {
        let id = UUID()
        var text: String
        var images: [PendingImage]
        var startedAt: Date
        var fireAt: Date
    }
    var delayedPrompts: [UUID: MobileDelayedPrompt] = [:]
    @ObservationIgnored private var delayedPromptTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var delayedPromptDelivered: [UUID: (Companion.ChatDetail) -> Void] = [:]
    @ObservationIgnored private var delayedPromptFailed: [UUID: (String) -> Void] = [:]
    /// In-flight inline draft-card edits per chat, awaited before any send/queue POST so
    /// auto-committed edits always reach the Mac service before the next turn starts.
    @ObservationIgnored private var pendingItemEdits: [UUID: Task<Void, Never>] = [:]
    var showingUsage = false
    var showingAgentBrowser = false
    /// Session that opened Agent Browser, so it jumps straight to that session's dedicated tab.
    var agentBrowserChatID: UUID? = nil
    /// Optional URL to open immediately once Agent Browser attaches (web URL or local Mac file:// URL).
    var agentBrowserPendingURL: String? = nil

    func openAgentBrowser(for chatID: UUID? = nil, url: String? = nil) {
        agentBrowserChatID = chatID
        if let url, !url.isEmpty {
            agentBrowserPendingURL = url
        }
        showingAgentBrowser = true
        hosts?.presentAgentBrowser(on: self)
    }
    /// A new chat may request the keyboard after its composer mounts.
    var pendingComposerFocus: UUID?
    /// Feedback (from the menu): the app's screenshot open in Mark Up.
    var feedbackSketch: SketchRequest?
    var feedbackProblem: String?
    /// Incremented when Feedback needs open sheets to dismiss before presenting Mark Up.
    var dismissSheetsToken = 0

    /// The Chatterbox project root session on this Mac alone.
    var localChatterboxProject: Companion.ChatSummary? {
        (chatList?.groups ?? []).lazy
            .filter { $0.kind == .projects }
            .flatMap(\.chats)
            .first {
                $0.agentID == nil && $0.nestedParentID == nil && $0.worktreeBranch == nil
                    && ($0.project ?? $0.title).caseInsensitiveCompare("Chatterbox") == .orderedSame
            }
    }

    /// The Chatterbox project root session across paired Macs (checks this Mac first, then
    /// the unified Desk host / remaining paired Macs so moving Chatterbox to Mac Studio works).
    var chatterboxProject: (owner: MobileStore, chat: Companion.ChatSummary)? {
        var candidates: [MobileStore] = [self]
        if let hosts {
            for mac in [hosts.deskHost] + hosts.paired where !candidates.contains(where: { $0 === mac }) {
                candidates.append(mac)
            }
        }
        for mac in candidates {
            if let found = mac.localChatterboxProject {
                return (mac, found)
            }
        }
        return nil
    }

    /// The Chatterbox project's session (one per project): where feedback goes.
    var feedbackChat: Companion.ChatSummary? {
        chatterboxProject?.chat
    }

    private func captureWindow(_ window: UIWindow) -> UIImage? {
        guard !window.isHidden, !window.bounds.isEmpty else { return nil }
        var complete = false
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            complete = window.drawHierarchy(in: window.bounds, afterScreenUpdates: false)
        }
        return complete ? image : nil
    }

    struct ScreenshotReview: Identifiable {
        let id = UUID()
        let parent: UUID
        let ownerKey: String
        let image: UIImage
    }

    var screenshotReview: ScreenshotReview?
    @ObservationIgnored private var presentingScreenshot = false

    /// Capture the source window before closing a sheet or changing keyboard focus.
    func startScreenshotSidechat(in window: UIWindow) {
        guard isPaired, !presentingScreenshot, screenshotReview == nil else { return }
        guard let target = chatterboxProject else {
            if isStale {
                screenshotProblem("Reconnect to your Mac and try again.", in: window)
            } else {
                screenshotProblem("Open the Chatterbox project on your Mac and try again.", in: window)
            }
            return
        }
        guard !target.owner.isStale else {
            screenshotProblem("Reconnect to \(target.owner.computerLabel) and try again.", in: window)
            return
        }
        guard let shot = captureWindow(window) else {
            screenshotProblem("Couldn’t capture this window. Try again.", in: window)
            return
        }
        presentingScreenshot = true
        let pairing = pairingID
        let ownerKey = target.owner.computerKey
        let parentID = target.chat.id
        Task {
            defer { presentingScreenshot = false }
            if let root = window.rootViewController, root.presentedViewController != nil {
                await withCheckedContinuation { finished in
                    root.dismiss(animated: false) { finished.resume() }
                }
                showingAgentBrowser = false
                hosts?.dismissAgentBrowser()
                showingUsage = false
                feedbackSketch = nil
                dismissSheetsToken &+= 1
            }
            guard isPaired, pairingID == pairing else { return }
            screenshotReview = ScreenshotReview(parent: parentID, ownerKey: ownerKey, image: shot)
        }
    }

    /// Only the confirmed name and parent go to the Mac. Notes and the PNG stay in the draft.
    func createScreenshotSidechat(_ review: ScreenshotReview, title: String,
                                  feedback: MobileReviewResult) async throws -> UUID {
        let owner = hosts?.paired.first(where: { $0.computerKey == review.ownerKey }) ?? self
        guard isPaired, owner.isPaired, screenshotReview?.id == review.id, owner.localChatterboxProject?.id == review.parent else {
            throw MobileError(message: "The Chatterbox project is no longer available.")
        }
        let result = try await owner.startSidechat(of: review.parent, title: title)
        guard isPaired, screenshotReview?.id == review.id else { throw CancellationError() }
        let id = result.summary.id
        guard id != review.parent, result.summary.sidechatOf == review.parent else {
            throw MobileError(message: "The Mac didn’t return a Chatterbox Sidechat.")
        }
        owner.composer(for: id).add(feedback, send: false)
        return id
    }

    /// Present over the source sheet without closing it or discarding the draft on failure.
    private func screenshotProblem(_ message: String, in window: UIWindow) {
        var presenter = window.rootViewController
        while let next = presenter?.presentedViewController { presenter = next }
        let alert = UIAlertController(title: "Couldn’t Start Screenshot Sidechat", message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        presenter?.present(alert, animated: true)
    }

    /// Feedback, step 1: a picture of the app as it looks now, opened in Mark Up.
    func startFeedback() {
        guard feedbackSketch == nil else { return }
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
        guard let window = windows.first(where: { $0.isKeyWindow && !$0.isHidden })
            ?? windows.first(where: { !$0.isHidden }) else { return }
        guard let shot = captureWindow(window) else {
            feedbackProblem = "Couldn’t capture this window. Try again."
            return
        }
        let hadModal = showingAgentBrowser || hosts?.agentBrowserPresentation != nil || showingUsage || window.rootViewController?.presentedViewController != nil
        if hadModal {
            showingAgentBrowser = false
            hosts?.dismissAgentBrowser()
            showingUsage = false
            dismissSheetsToken &+= 1
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(380))
                guard let self, self.feedbackSketch == nil else { return }
                if window.rootViewController?.presentedViewController != nil {
                    window.rootViewController?.dismiss(animated: false)
                    try? await Task.sleep(for: .milliseconds(100))
                }
                self.feedbackSketch = SketchRequest(background: shot)
            }
        } else {
            feedbackSketch = SketchRequest(background: shot)
        }
    }

    /// Feedback, step 2: the marked-up screenshot waits in the Chatterbox session's message
    /// box, which opens, for you to type what's wrong and send.
    func placeFeedback(_ result: MobileReviewResult) {
        guard let target = chatterboxProject else {
            feedbackProblem = "Feedback goes to the Chatterbox project's session. Open Chatterbox's folder as a project on the Mac."
            return
        }
        // Waits in the box for you to add to it and send (Shelby, 2026-11-20); a review's Send
        // is what sends at once.
        target.owner.composer(for: target.chat.id).add(result, send: false)
        // The image log (MobileImageTrace) no longer rides along (Shelby, 2026-11-20): the
        // picture loading it was for works now.
        pendingChatOwnerKey = target.owner.computerKey
        pendingChat = target.chat.id
    }

    func placeFeedback(_ image: UIImage, notes: String = "") {
        guard let data = image.pngData() else {
            feedbackProblem = "Feedback goes to the Chatterbox project's session. Open Chatterbox's folder as a project on the Mac."
            return
        }
        placeFeedback(MobileReviewResult(text: notes, images: [PendingImage(preview: image, upload: .init(name: "Screenshot", data: data))]))
    }

    private static let preferredClipboardImageTypes: [String] = [
        UTType.png.identifier,
        UTType.heic.identifier,
        UTType.jpeg.identifier,
        UTType.webP.identifier,
        UTType.gif.identifier,
    ]

    /// Reads images (keeping original PNG/HEIC/JPEG/WebP/GIF bytes without recompressing) and,
    /// unless `imagesOnly` is set, plain text / URLs from `UIPasteboard.general` into a chat's
    /// composer draft without sending.
    /// Reads clipboard images (and optionally text/URLs) without requiring an existing chat ID.
    func readClipboard(imagesOnly: Bool = false) -> (images: [PendingImage], texts: [String], problem: String?) {
        let board = UIPasteboard.general
        guard board.numberOfItems > 0 else { return ([], [], nil) }

        var pastedImages: [PendingImage] = []
        var pastedTexts: [String] = []
        var problem: String?

        func appendImageData(_ data: Data) -> Bool {
            let usage = PromptUpload(bytes: data.count)
            if usage.isOver {
                problem = "Pasted image is too large (\(usage.label)). Choose a smaller file."
                return true
            }
            guard let pending = PendingImage.make(from: data, name: "Pasted image") else { return false }
            pastedImages.append(pending)
            return true
        }

        for (index, types) in (board.types(forItemSet: nil) ?? []).enumerated() {
            let item = IndexSet(integer: index)
            let imageTypes = types.filter { UTType($0)?.conforms(to: .image) == true }
            if !imageTypes.isEmpty {
                var handled = false
                let preferred = Self.preferredClipboardImageTypes.filter { imageTypes.contains($0) }
                for type in preferred {
                    if let data = board.data(forPasteboardType: type, inItemSet: item)?.first,
                       appendImageData(data) {
                        handled = true
                        break
                    }
                }
                if !handled {
                    for type in imageTypes where !preferred.contains(type) {
                        if let image = board.values(forPasteboardType: type, inItemSet: item)?.first as? UIImage,
                           let png = image.pngData(),
                           appendImageData(png) {
                            handled = true
                            break
                        }
                        if let data = board.data(forPasteboardType: type, inItemSet: item)?.first {
                            if let png = UIImage(data: data)?.pngData(), appendImageData(png) {
                                handled = true
                                break
                            }
                            if appendImageData(data) {
                                handled = true
                                break
                            }
                        }
                    }
                }
                continue
            }

            guard !imagesOnly else { continue }
            if let type = types.first(where: { UTType($0)?.conforms(to: .plainText) == true }) {
                let text = (board.values(forPasteboardType: type, inItemSet: item)?.first as? String)
                    ?? board.data(forPasteboardType: type, inItemSet: item)?.first.flatMap { String(data: $0, encoding: .utf8) }
                if let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    pastedTexts.append(text)
                }
            } else if let type = types.first(where: { UTType($0)?.conforms(to: .url) == true }) {
                let raw = board.values(forPasteboardType: type, inItemSet: item)?.first
                let urlText = (raw as? URL)?.absoluteString
                    ?? (raw as? String)
                    ?? board.data(forPasteboardType: type, inItemSet: item)?.first.flatMap { String(data: $0, encoding: .utf8) }
                if let urlText, !urlText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    pastedTexts.append(urlText)
                }
            }
        }

        if pastedImages.isEmpty && pastedTexts.isEmpty && problem == nil {
            if board.hasImages, let images = board.images {
                for image in images {
                    if let png = image.pngData() { _ = appendImageData(png) }
                }
            } else if !imagesOnly, board.hasStrings, let strings = board.strings {
                pastedTexts.append(contentsOf: strings.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
            } else if !imagesOnly, board.hasURLs, let urls = board.urls {
                pastedTexts.append(contentsOf: urls.map(\.absoluteString).filter { !$0.isEmpty })
            }
        }
        return (pastedImages, pastedTexts, problem)
    }

    func pasteClipboard(into chatID: UUID, imagesOnly: Bool = false) {
        let result = readClipboard(imagesOnly: imagesOnly)
        let draft = composer(for: chatID)
        if !result.images.isEmpty {
            draft.images.append(contentsOf: result.images)
        }
        if !result.texts.isEmpty {
            let joined = result.texts.joined(separator: "\n")
            let existing = draft.text.trimmingCharacters(in: .whitespacesAndNewlines)
            draft.text = existing.isEmpty ? joined : draft.text + "\n\n" + joined
        }
        if let problem = result.problem {
            draft.attachmentProblem = problem
        }
    }

    func composer(for chat: UUID) -> MobileComposerDraft<PendingImage> {
        if let existing = composers[chat] { return existing }
        let state = MobileComposerDraft(text: drafts[chat] ?? "", images: pendingImages[chat] ?? [],
            persistText: { [weak self] in self?.saveDraft($0, for: chat) },
            persistImages: { [weak self] in self?.pendingImages[chat] = $0.isEmpty ? nil : $0 })
        composers[chat] = state
        return state
    }

    func saveDraft(_ text: String, for chat: UUID) {
        drafts[chat] = text.isEmpty ? nil : text
        if text.isEmpty,
           let draft = composers[chat],
           draft.images.isEmpty,
           !draft.sending,
           !draft.sendPending {
            composers[chat] = nil
        }
        draftSaveTask?.cancel()
        if text.isEmpty {
            flushDrafts()
        } else {
            draftSaveTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(300))
                guard !Task.isCancelled else { return }
                self?.flushDrafts()
            }
        }
    }

    private func flushDrafts() {
        draftSaveTask = nil
        AppPreferences.defaults.set(
            Dictionary(uniqueKeysWithValues: drafts.map { ($0.key.uuidString, $0.value) }),
            forKey: scoped("drafts")
        )
    }

    var isPaired: Bool { connection != nil && token != nil }

    init(hostID: UUID? = nil) {
        self.hostID = hostID
        transcripts = MobileTranscriptCache(hostID: hostID)
        if let hostID {
            let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            imageCache = MobileImageCache(folder: base.appendingPathComponent(hostID.uuidString).appendingPathComponent("Images"), hostID: hostID)
            seenReplies = MobileSeenReplies(hostID: hostID)
            dismissals = MobileActivityDismissals(hostID: hostID)
        } else {
            imageCache = .shared
            seenReplies = .shared
            dismissals = .shared
        }
        #if CHATTERBOX_RELAY
        keychain = DevKeychain(hostID: hostID)
        #if RELAY_TEST && targetEnvironment(simulator)
        // The simulator retains Keychain items even across app uninstalls.
        if ProcessInfo.processInfo.environment["RESET_TEST_IDENTITY"] == "yes" { keychain.clear() }
        #endif
        _ = RelayNetwork.shared
        if let saved = keychain.read(), let identity = try? saved.identity() {
            authority = saved.pin
            secureSession = DevTrust(pin: saved.pin, identity: identity).session()
            encryptedConnection = true
            let known = AppPreferences.defaults.stringArray(forKey: scoped("devKnownAddresses")) ?? saved.hosts
            connection = Connection(macName: saved.macName, hosts: DevRoute.hosts(known))
            token = saved.token
        }
        #endif
        #if !CHATTERBOX_DEV
        // Existing installs keep their current connection until explicitly upgraded.
        if hostID == nil, connection == nil {
            restoreLegacyConnection()
        }
        #endif
        chatsUpdatedAt = AppPreferences.defaults.object(forKey: scoped("chatsUpdatedAt")) as? Date
        transcripts.compactExistingTranscripts()
        if isPaired {
            chatList = transcripts.loadList()
            syncExtensionAccess()
        }
        let saved = AppPreferences.defaults.dictionary(forKey: scoped("drafts")) as? [String: String] ?? [:]
        drafts = Dictionary(uniqueKeysWithValues: saved.compactMap { key, value in UUID(uuidString: key).map { ($0, value) } })
        offlineQueue = loadOfflineQueue()
    }

    #if !CHATTERBOX_DEV
    private func restoreLegacyConnection() {
        if let data = AppPreferences.defaults.data(forKey: "connection") {
            connection = try? JSONDecoder().decode(Connection.self, from: data)
        }
        token = Keychain.read("token")
        #if DEBUG
        // Unsigned simulator fixtures cannot reliably retain Keychain items. An explicit
        // synthetic token tests cached startup without changing signed device pairing. Only for
        // a local fixture server (each test run has its own port), never the real companion.
        let env = ProcessInfo.processInfo.environment
        if token == nil, env["CHATTERBOX_TEST_HOST"] == "127.0.0.1",
           let port = env["CHATTERBOX_TEST_PORT"].flatMap(UInt16.init), port != Companion.port {
            token = env["CHATTERBOX_TEST_PAIR_TOKEN"]
            #if RELAY_TEST && targetEnvironment(simulator)
            if token != nil { connection = Connection(macName: "Relay test Mac", hosts: ["127.0.0.1"]) }
            #endif
        }
        #endif
    }
    #endif

    // MARK: - Pairing

    #if CHATTERBOX_RELAY
    func pairEncrypted(_ input: String) async throws {
        guard !encryptedConnection, !pairingInProgress else { return }
        let previous = isPaired ? token : nil
        let invitation = try DevInvitation(input)
        if hosts?.paired.contains(where: { $0 !== self && $0.authority == invitation.authority }) == true {
            throw MobileError(message: "This Mac is already paired. Choose it in Settings to switch.")
        }
        pairingInProgress = true
        defer { pairingInProgress = false }
        let session = DevTrust(pin: invitation.authority).session()
        defer { session.invalidateAndCancel() }
        let body = try JSONEncoder().encode(Companion.PairRequest(code: invitation.secret, deviceName: UIDevice.current.name))
        keychain.clear()
        let publicKey = try keychain.makeKey()
        var committed = false
        defer { if !committed { keychain.clear() } }
        for address in DevRoute.hosts(invitation.addresses) {
            var req = request(host: address, path: "/v1/pair", method: "POST", body: body, token: nil, secure: true)
            if let previous {
                let proof = PairingUpgrade.proof(hash: PairingUpgrade.hash(previous), secret: invitation.secret)
                req.setValue(proof, forHTTPHeaderField: PairingUpgrade.header)
            }
            req.setValue(publicKey.base64EncodedString(), forHTTPHeaderField: "X-Device-Key")
            req.timeoutInterval = 6
            let (data, response): (Data, URLResponse)
            do { (data, response) = try await session.data(for: req) }
            catch {
                try Task.checkCancellation()
                continue
            }
            try checkStatus(data, response)
            guard let certificate = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "X-Device-Certificate"),
                  let der = Data(base64Encoded: certificate) else {
                throw MobileError(message: "The Mac didn’t provide a device certificate.")
            }
            let reply = try Companion.decoder.decode(Companion.PairResponse.self, from: data)
            let record = DevCredential(pin: invitation.authority, certificate: der, token: reply.token,
                                       macName: reply.macName, hosts: invitation.addresses)
            let identity = try record.install(in: keychain)
            let verified = DevTrust(pin: record.pin, identity: identity).session()
            // Require proof that this device can use its new private key before entering the app.
            var verifiedHosts = record.hosts
            let probe = request(host: address, path: "/v1/addresses", method: "GET", body: nil, token: record.token, secure: true)
            do {
                let (bytes, answer) = try await verified.data(for: probe)
                try checkStatus(bytes, answer)
                let reply = try Companion.decoder.decode(Companion.Addresses.self, from: bytes)
                verifiedHosts += reply.addresses.filter { InternetRelay.host($0) != nil }
            } catch {
                verified.invalidateAndCancel()
                throw MobileError(message: "Couldn’t verify the new pairing. Remove the device on your Mac and scan a fresh invitation.")
            }
            committed = true
            authority = record.pin
            secureSession = verified
            encryptedConnection = true
            if hostID == nil { AppPreferences.defaults.removeObject(forKey: "connection") }
            lastAnswered = nil
            activeRoute = DevRoute.label(address)
            token = record.token
            if hostID == nil { Keychain.delete("token") }
            resetWidgetUsage()
            connection = Connection(macName: record.macName, hosts: DevRoute.hosts(verifiedHosts))
            saveConnection()
            problem = nil
            syncedPush = nil
            Task {
                await syncPushRegistration(force: true)
                await loadChats(force: true)
            }
            return
        }
        throw MobileError(message: "Couldn’t verify this Mac. Check that both devices are on the same Wi-Fi and try a new invitation.")
    }
    #endif
    #if !CHATTERBOX_RELAY
    func pair(host: String, code: String) async throws {
        let body = try JSONEncoder().encode(Companion.PairRequest(code: code, deviceName: UIDevice.current.name))
        let (data, response) = try await companionSession.data(for: request(host: host, path: "/v1/pair", method: "POST", body: body, token: nil))
        try checkStatus(data, response)
        let reply = try Companion.decoder.decode(Companion.PairResponse.self, from: data)
        resetWidgetUsage()
        var hosts = [host]
        for address in reply.addresses where !hosts.contains(address) { hosts.append(address) }
        token = reply.token
        Keychain.save("token", reply.token)
        connection = Connection(macName: reply.macName, hosts: hosts)
        saveConnection()
        problem = nil
        syncedPush = nil
        await syncPushRegistration(force: true)
    }

    #endif

    @ObservationIgnored private var prefetched: [UUID: (updatedAt: Date, at: Date)] = [:]
    @ObservationIgnored private var prefetchedMediaKeys: Set<String> = []
    @ObservationIgnored private var inFlightBatchItems: [String: Task<Data?, Never>] = [:]

    /// The two most recently active chats, saved ahead so they open with their text — plus
    /// background batch prefetch of recent replies' display images & GIFs across active chats.
    private func prefetchRecent() {
        let sorted = (chatList?.groups.flatMap(\.chats) ?? []).sorted { $0.updatedAt > $1.updatedAt }
        for chat in sorted.prefix(2) {
            if let last = prefetched[chat.id], last.updatedAt == chat.updatedAt || Date().timeIntervalSince(last.at) < 60 { continue }
            prefetched[chat.id] = (chat.updatedAt, Date())
            Task { if case .detail(let saved)? = try? await detail(chat.id, since: nil) { transcripts.save(saved) } }
        }
        #if DEBUG
        if ProcessInfo.processInfo.environment["CHATTERBOX_TEST_IMAGE_VISIBILITY"] == "missing" { return }
        #endif
        guard MobileAppState.shared.isActive else { return }
        for chat in sorted.prefix(4) {
            guard let media = chat.latestMedia, !media.isEmpty else { continue }
            prefetchMediaBatch(media, in: chat.id)
        }
    }

    /// Fetches missing display images/GIFs for a reply in one single batched HTTP request
    /// (`POST /v1/chats/<id>/files/batch`), storing results straight into the shared caches.
    /// Individual `RemoteImage` / `RemoteMedia` views awaiting the same key join this in-flight batch.
    func prefetchMediaBatch(_ files: [Companion.File], in chat: UUID) {
        guard isPaired, !files.isEmpty else { return }
        let stills = files.filter { $0.isImage && ($0.name as NSString).pathExtension.lowercased() != "gif" }
        let maxPixels = stills.count > 1 ? MobileSharedMedia.gridDisplayPixels : MobileSharedMedia.singleDisplayPixels
        struct Spec {
            let file: Companion.File
            let cacheKey: String
            let maxPixels: Int?
            let isStill: Bool
        }
        var pending: [Spec] = []
        for file in files.prefix(MobileSharedMedia.maxBatchItems) {
            let isGIF = (file.name as NSString).pathExtension.lowercased() == "gif"
            let isStill = file.isImage && !isGIF
            guard isStill || isGIF else { continue }
            let key = isStill
                ? MobileImageCache.key(chat: chat, file: file, size: String(maxPixels))
                : scoped(MobileSharedMedia.mediaCacheKey(chat: chat, fileID: file.id, revision: file.revision))
            if isStill {
                if imageCache.memoryImage(key) != nil || imageCache.hasOnDisk(key) { continue }
            } else {
                if MobileMediaCache.shared.hasOnDisk(key) { continue }
            }
            if inFlightBatchItems[key] != nil || prefetchedMediaKeys.contains(key) { continue }
            prefetchedMediaKeys.insert(key)
            pending.append(Spec(file: file, cacheKey: key, maxPixels: isStill ? maxPixels : nil, isStill: isStill))
        }
        guard !pending.isEmpty else { return }
        let requestBody: Data
        do {
            let entries = pending.map { Companion.BatchFilesRequest.Entry(id: $0.file.id, max: $0.maxPixels) }
            requestBody = try JSONEncoder().encode(Companion.BatchFilesRequest(items: entries))
        } catch { return }

        let batchTask = Task<[UUID: Data], Never> { [weak self] in
            guard let self, let data = try? await self.rawReadBatch("/v1/chats/\(chat.uuidString)/files/batch", body: requestBody) else {
                return [:]
            }
            let frames = MobileSharedMedia.decodeBatchFrames(data)
            var byID: [UUID: Data] = [:]
            for frame in frames { byID[frame.id] = frame.data }
            return byID
        }

        for spec in pending {
            let itemTask = Task<Data?, Never> { [weak self] in
                let results = await batchTask.value
                let bytes = results[spec.file.id]
                if let bytes {
                    if spec.isStill {
                        self?.imageCache.storeRaw(bytes, as: spec.cacheKey)
                    } else {
                        MobileMediaCache.shared.store(bytes, as: spec.cacheKey)
                    }
                } else {
                    self?.prefetchedMediaKeys.remove(spec.cacheKey)
                }
                self?.inFlightBatchItems.removeValue(forKey: spec.cacheKey)
                return bytes
            }
            inFlightBatchItems[spec.cacheKey] = itemTask
        }
    }

    /// Sends a read-only POST batch fetch without mutation preflight overhead.
    private func rawReadBatch(_ path: String, body: Data) async throws -> Data {
        guard let connection, let token else { throw MobileError(message: "This device isn't paired.") }
        var lastError: Error = MobileError(message: "No saved Mac address is available.")
        for host in routes(connection) {
            try Task.checkCancellation()
            var req = request(host: host, path: path, method: "POST", body: body, token: token)
            req.timeoutInterval = 30
            do {
                let (data, response) = try await companionSession.data(for: req)
                if let http = response as? HTTPURLResponse {
                    if http.statusCode == 401 { if self.token == token { forget() }; throw MobileError(message: "Pair again.") }
                    if http.statusCode != 200 { throw MobileError(message: "Batch failed (\(http.statusCode))") }
                }
                lastAnswered = (host, Date())
                if host != connection.hosts.first { moveToFront(host) }
                return data
            } catch let err as MobileError { throw err }
            catch {
                try Task.checkCancellation()
                lastError = error
            }
        }
        throw lastError
    }

    func forget() {
        screenshotReview = nil
        pendingComposerFocus = nil
        resetWidgetUsage()
        listRefresh?.cancel()
        listRefresh = nil
        listRefreshID = UUID()
        listRefreshForced = false
        hasRefreshedChats = false
        transcripts.clear()
        imageCache.clear()
        clearOfflineQueue()
        ComputerNames.shared.clear(for: computerKey)
        prefetched = [:]
        // Capture the authenticated request before erasing pairing. Best effort; removing
        // the device on the Mac always revokes it, even when this phone is offline.
        if let host = connection?.hosts.first, let token {
            let revoke = request(host: host, path: "/v1/push", method: "DELETE", body: nil, token: token)
            companionSession.dataTask(with: revoke).resume()
        }
        syncedPush = nil

        #if CHATTERBOX_RELAY
        secureSession?.finishTasksAndInvalidate()
        secureSession = nil
        authority = nil
        encryptedConnection = false
        keychain.clear()
        AppPreferences.defaults.removeObject(forKey: scoped("devKnownAddresses"))
        relayOnly = false
        internetOnly = false
        activeRoute = nil
        #endif
        if hostID == nil {
            Keychain.delete("token")
            MobileSharedMedia.clearAccess()
        }
        prefetchedMediaKeys.removeAll()
        for task in inFlightBatchItems.values { task.cancel() }
        inFlightBatchItems.removeAll()
        token = nil
        connection = nil
        chatList = nil
        latestDesk = nil
        if hostID == nil { AppPreferences.defaults.removeObject(forKey: "connection") }
        chatsUpdatedAt = nil
        AppPreferences.defaults.removeObject(forKey: scoped("chatsUpdatedAt"))
        AppPreferences.defaults.removeObject(forKey: scoped("drafts"))
        drafts.removeAll()
        hosts?.removed(self)
    }

    // MARK: - Calls

    /// Refreshes a paired Mac's live chat list, unread state, routes and hubs.
    func refreshDirectory() async {
        guard isPaired else { return }
        await loadChats(force: false)
    }

    func loadChats(force: Bool = false) async {
        // The iPad/Duo can show several tabs/navigation columns sharing this store.
        // Await one in-flight refresh instead of sending overlapping list requests.
        if let listRefresh {
            let wasForced = listRefreshForced
            await listRefresh.value
            if !force || wasForced { return }
        }
        let id = UUID()
        listRefreshID = id
        listRefreshForced = force
        let task = Task { await fetchChats(force: force) }
        listRefresh = task
        await task.value
        if listRefreshID == id {
            listRefresh = nil
            listRefreshForced = false
        }
    }

    // Only send to a Mac that advertised palette support in a live response.
    // On a failed write the local version remains newer and the next poll retries.
    @ObservationIgnored private var hostColors: Companion.ModelColors?
    @ObservationIgnored private var sendingColors = false

    func setModelColors(_ edits: [String:String]) {
        MobileModelColors.shared.choose(edits)
        syncModelColors()
    }

    private func syncModelColors() {
        guard let hostColors, !sendingColors, isPaired else { return }
        let colors = MobileModelColors.shared
        colors.accept(hostColors)
        guard colors.palette != hostColors else { return }
        let pairing = pairingID
        sendingColors = true
        Task {
            defer { sendingColors = false }
            do {
                let saved: Companion.ModelColors = try await call("/v1/model-colors", method: "POST",
                    body: Companion.encoder.encode(colors.palette))
                guard pairing == pairingID, isPaired, saved.isValid else { return }
                self.hostColors = saved
                colors.accept(saved)
            } catch { /* Retry after the next successful list poll. */ }
        }
    }

    private func fetchChats(force: Bool) async {
        do {
            // Only send ?since= once this launch holds a live list and the connection is healthy;
            // explicit pull-to-refresh or post-mutation reloads pass force: true for a full list.
            let since: Int? = (!force && hasRefreshedChats && problem == nil) ? chatList?.revision : nil
            let path = "/v1/chats" + (since.map { "?since=\($0)" } ?? "")
            let data = try await raw(path)
            guard !Task.isCancelled, isPaired else { return }
            let decoded: Companion.ChatList? = try await Task.detached(priority: .userInitiated) {
                let decoder = Companion.makeDecoder()
                if let unchanged = try? decoder.decode(Companion.Unchanged.self, from: data), unchanged.unchanged {
                    return nil
                }
                return try decoder.decode(Companion.ChatList.self, from: data)
            }.value
            guard !Task.isCancelled, isPaired else { return }
            guard let fresh = decoded else {
                let now = Date()
                if chatsUpdatedAt.map({ now.timeIntervalSince($0) >= 30 }) ?? true {
                    chatsUpdatedAt = now
                    AppPreferences.defaults.set(chatsUpdatedAt, forKey: scoped("chatsUpdatedAt"))
                }
                hasRefreshedChats = true
                syncModelColors()
                refreshWidgetUsage()
                await syncPushRegistration()
                if now.timeIntervalSince(addressesChecked) > 60 { await refreshAddresses() }
                return
            }
            hostColors = fresh.modelColors
            syncModelColors()
            chatList = fresh
            seenReplies.mergeServerSeen(fresh.seenAt)
            chatsUpdatedAt = Date()
            AppPreferences.defaults.set(chatsUpdatedAt, forKey: scoped("chatsUpdatedAt"))
            hasRefreshedChats = true
            transcripts.saveList(fresh)
            if hosts == nil || hosts?.active === self {
                Task { await loadHubs() }
                prefetchRecent()
            }
            refreshWidgetUsage()
            await syncPushRegistration()
            if Date().timeIntervalSince(addressesChecked) > 60 { await refreshAddresses() }
        } catch {
            guard !Task.isCancelled else { return }
            note(error)
            // The Mac can't be reached: last session's chats, with their saved text, still show.
            if chatList == nil, isPaired { chatList = transcripts.loadList() }
            if hubList == nil, isPaired { hubList = transcripts.loadHubs() }
        }
    }

    /// Creation must resolve the Space against a live directory, never a cached path.
    func creationHubs() async throws -> Companion.HubList {
        try await call("/v1/hubs")
    }

    func loadHubs(force: Bool = false) async {
        guard isPaired else { return }
        if let hubsRefresh {
            await hubsRefresh.value
            if !force { return }
        }
        let task = Task {
            do {
                let fresh: Companion.HubList = try await call("/v1/hubs")
                guard !Task.isCancelled, isPaired else { return }
                hubList = fresh
                transcripts.saveHubs(fresh)
            } catch {
                if hubList == nil, isPaired { hubList = transcripts.loadHubs() }
            }
        }
        hubsRefresh = task
        await task.value
        hubsRefresh = nil
    }

    func hubContext(hubID: UUID, spaceFolder: String? = nil) async throws -> Companion.HubContextDocument {
        var path = "/v1/hubs/\(hubID.uuidString)/context"
        if let spaceFolder, !spaceFolder.isEmpty,
           let encoded = spaceFolder.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            path += "?spaceFolder=\(encoded)"
        }
        return try await call(path)
    }

    func saveHubContext(hubID: UUID, spaceFolder: String? = nil, content: String) async throws -> Companion.HubContextDocument {
        let body = try Companion.encoder.encode(Companion.HubContextUpdateRequest(content: content, spaceFolder: spaceFolder))
        return try await call("/v1/hubs/\(hubID.uuidString)/context", method: "POST", body: body)
    }

    func spaceIconData(folder: String) async -> Data? {
        guard let encoded = folder.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) else { return nil }
        return try? await raw("/v1/hubs/space-icon?folder=\(encoded)")
    }

    @ObservationIgnored private var syncedPush: Companion.PushRegistration?
    @ObservationIgnored private var lastAttemptedPush: Companion.PushRegistration?
    @ObservationIgnored private var pushSyncing = false
    @ObservationIgnored private var pushChecked = Date.distantPast
    func syncPushRegistration(force: Bool = false) async {
        guard hostID == nil, isPaired, !pushSyncing else { return }
        let service = MobilePushNotifications.shared
        guard let registration = service.registration else { return }
        // A changed token or setting syncs immediately; only retries of the same failed payload back off 30s.
        let changedSinceSync = registration != syncedPush
        let changedSinceAttempt = registration != lastAttemptedPush
        guard force || (changedSinceSync && (changedSinceAttempt || Date().timeIntervalSince(pushChecked) > 30)) else { return }
        pushSyncing = true; pushChecked = Date(); lastAttemptedPush = registration
        defer { pushSyncing = false }
        do {
            let body = try JSONEncoder().encode(registration)
            _ = try await raw("/v1/push", method: "POST", body: body)
            syncedPush = registration
            service.synced()
        } catch { service.syncFailed(error) }
    }

    @ObservationIgnored private var addressesChecked = Date.distantPast

    /// Learns the Mac's current addresses, such as its Tailscale one if Tailscale was off when
    /// this phone paired, so it can still reach the Mac away from home.
    static func isTailscale(_ host: String) -> Bool {
        let parts = host.split(separator: ".").compactMap { Int($0) }
        return (parts.count == 4 && parts[0] == 100 && (64...127).contains(parts[1])) || host.lowercased().hasPrefix("fd7a:115c:a1e0")
    }

    private func refreshAddresses() async {
        addressesChecked = Date()
        #if CHATTERBOX_RELAY
        let tokenAtStart = token
        #endif
        guard let connection, let reply: Companion.Addresses = try? await call("/v1/addresses") else { return }
        #if CHATTERBOX_RELAY
        guard self.token == tokenAtStart else { return }
        let hosts = encryptedConnection ? DevRoute.hosts(reply.addresses) : Self.prunedHosts(connection.hosts, current: reply.addresses)
        guard !hosts.isEmpty else { return }
        if !hosts.contains(where: { InternetRelay.host($0) != nil }) { internetOnly = false }
        #else
        let hosts = Self.prunedHosts(connection.hosts, current: reply.addresses)
        #endif
        guard hosts != connection.hosts else { return }
        self.connection?.hosts = hosts
        saveConnection()
    }

    static func prunedHosts(_ hosts: [String], current: [String]) -> [String] {
        CompanionRetry.prunedHosts(hosts, current: current, isTailscale: isTailscale)
    }

    enum DetailResult: Sendable {
        case unchanged
        case detail(Companion.ChatDetail)
    }

    func detail(_ id: UUID, since revision: Int?) async throws -> DetailResult {
        let path = "/v1/chats/\(id.uuidString)" + (revision.map { "?since=\($0)" } ?? "")
        let data = try await raw(path)
        return try await Task.detached(priority: .userInitiated) {
            let decoder = Companion.makeDecoder()
            if let unchanged = try? decoder.decode(Companion.Unchanged.self, from: data), unchanged.unchanged {
                return .unchanged
            }
            return .detail(try decoder.decode(Companion.ChatDetail.self, from: data))
        }.value
    }

    func stageDelayedPrompt(for chatID: UUID, text: String, images: [PendingImage], seconds: Int,
                            onDelivered: @escaping (Companion.ChatDetail) -> Void,
                            onError: @escaping (String) -> Void) {
        let now = Date()
        let fireAt = now.addingTimeInterval(Double(seconds))
        delayedPromptDelivered[chatID] = onDelivered
        delayedPromptFailed[chatID] = onError
        if var existing = delayedPrompts[chatID] {
            existing.text = SendDelayPreference.combine(existing.text, with: text)
            existing.images.append(contentsOf: images)
            existing.startedAt = now
            existing.fireAt = fireAt
            delayedPrompts[chatID] = existing
        } else {
            delayedPrompts[chatID] = MobileDelayedPrompt(
                text: text.trimmingCharacters(in: .whitespacesAndNewlines),
                images: images,
                startedAt: now,
                fireAt: fireAt
            )
        }
        delayedPromptTasks[chatID]?.cancel()
        delayedPromptTasks[chatID] = Task { @MainActor [weak self] in
            let wait = max(0.05, fireAt.timeIntervalSinceNow)
            try? await Task.sleep(for: .milliseconds(Int((wait * 1000).rounded())))
            guard !Task.isCancelled, let self,
                  let prompt = self.delayedPrompts[chatID], prompt.fireAt == fireAt else { return }
            self.delayedPromptTasks[chatID] = nil
            await self.deliverDelayedPrompt(for: chatID, now: false)
        }
    }

    func flushDelayedPrompt(for chatID: UUID, appendingText text: String = "", images: [PendingImage] = [], now: Bool = false,
                            onDelivered: ((Companion.ChatDetail) -> Void)? = nil,
                            onError: ((String) -> Void)? = nil) async {
        delayedPromptTasks.removeValue(forKey: chatID)?.cancel()
        if let onDelivered { delayedPromptDelivered[chatID] = onDelivered }
        if let onError { delayedPromptFailed[chatID] = onError }
        if var existing = delayedPrompts[chatID], !text.isEmpty || !images.isEmpty {
            existing.text = SendDelayPreference.combine(existing.text, with: text)
            existing.images.append(contentsOf: images)
            delayedPrompts[chatID] = existing
        }
        await deliverDelayedPrompt(for: chatID, now: now)
    }

    func recallDelayedPrompt(for chatID: UUID) -> MobileDelayedPrompt? {
        delayedPromptTasks.removeValue(forKey: chatID)?.cancel()
        delayedPromptDelivered[chatID] = nil
        delayedPromptFailed[chatID] = nil
        return delayedPrompts.removeValue(forKey: chatID)
    }

    private func deliverDelayedPrompt(for chatID: UUID, now: Bool) async {
        guard let prompt = delayedPrompts.removeValue(forKey: chatID) else { return }
        let delivered = delayedPromptDelivered.removeValue(forKey: chatID)
        let failed = delayedPromptFailed.removeValue(forKey: chatID)
        do {
            let result = try await send(prompt.text, images: prompt.images.map(\.upload), now: now, to: chatID)
            transcripts.save(result)
            delivered?(result)
        } catch let error as MobileError where error.isUnreachable && !prompt.text.hasPrefix("!") {
            enqueueOffline(text: prompt.text, images: prompt.images.map(\.upload), for: chatID)
        } catch {
            let state = composer(for: chatID)
            state.text = SendDelayPreference.combine(prompt.text, with: state.text)
            if !prompt.images.isEmpty { state.images.insert(contentsOf: prompt.images, at: 0) }
            failed?(error.localizedDescription)
        }
    }

    // MARK: - Offline Queue

    private var offlineQueueFile: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(scoped("ChatterboxMobile"), isDirectory: true)
        #if DEBUG
        if let suite = ProcessInfo.processInfo.environment["CHATTERBOX_PREFERENCES_SUITE"], !suite.isEmpty {
            let safe = suite.replacingOccurrences(of: "/", with: "_")
            return base.appendingPathComponent("OfflineQueue-\(safe).json")
        }
        #endif
        #if CHATTERBOX_DEV
        // Do not replay queued plaintext-era requests against a newly paired identity.
        return base.appendingPathComponent("EncryptedConnectionQueue.json")
        #else
        return base.appendingPathComponent("OfflineQueue.json")
        #endif
    }

    private func loadOfflineQueue() -> [OfflineQueuedMessage] {
        guard let data = try? Data(contentsOf: offlineQueueFile),
              let items = try? Companion.decoder.decode([OfflineQueuedMessage].self, from: data) else { return [] }
        return items
    }

    private func saveOfflineQueue() {
        let url = offlineQueueFile
        if offlineQueue.isEmpty {
            try? FileManager.default.removeItem(at: url)
            return
        }
        guard let data = try? Companion.encoder.encode(offlineQueue) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    private func clearOfflineQueue() {
        offlineQueue = []
        offlineFlushed = nil
        try? FileManager.default.removeItem(at: offlineQueueFile)
    }

    func offlineQueued(for chatID: UUID) -> [OfflineQueuedMessage] {
        offlineQueue.filter { $0.chatID == chatID }
    }

    @discardableResult
    func enqueueOffline(text: String, images: [Companion.Upload] = [], for chatID: UUID) -> OfflineQueuedMessage {
        let item = OfflineQueuedMessage(chatID: chatID, text: text.trimmingCharacters(in: .whitespacesAndNewlines), images: images)
        offlineQueue.append(item)
        saveOfflineQueue()
        return item
    }

    func removeOfflineQueued(_ id: UUID) {
        offlineQueue.removeAll { $0.id == id }
        saveOfflineQueue()
    }

    func recallOfflineQueued(_ id: UUID) {
        guard let index = offlineQueue.firstIndex(where: { $0.id == id }) else { return }
        let item = offlineQueue.remove(at: index)
        saveOfflineQueue()
        let state = composer(for: item.chatID)
        state.text = SendDelayPreference.combine(item.text, with: state.text)
        if !item.images.isEmpty {
            let restored: [PendingImage] = item.images.compactMap { upload in
                let preview = UIImage(data: upload.data) ?? UIImage(systemName: "doc.fill") ?? UIImage()
                return PendingImage(preview: preview, upload: upload)
            }
            if !restored.isEmpty { state.images.insert(contentsOf: restored, at: 0) }
        }
    }

    /// Pushes any locally held offline prompts into their chat's real queue on the Mac (`queue: true`).
    func flushOfflineQueue() async {
        guard isPaired, !flushingOfflineQueue, !offlineQueue.isEmpty else { return }
        flushingOfflineQueue = true
        defer { flushingOfflineQueue = false }
        let snapshot = offlineQueue.map(\.id)
        for id in snapshot {
            if let hosts, hosts.active !== self { break }
            guard isPaired, let item = offlineQueue.first(where: { $0.id == id }) else { continue }
            do {
                let detail = try await send(item.text, images: item.images, now: false, queue: true, sendNext: false, to: item.chatID)
                offlineQueue.removeAll { $0.id == id }
                saveOfflineQueue()
                transcripts.save(detail)
                let nextSeq = (offlineFlushed?.seq ?? 0) + 1
                offlineFlushed = (item.chatID, nextSeq)
            } catch let error as MobileError where error.isUnreachable {
                // Still offline: stop flushing for now and keep remaining items safely on-device.
                break
            } catch {
                // The Mac answered with an error (e.g. chat deleted): keep the prompt with its error
                // so the user can still copy, edit, or dismiss it, and continue flushing other items.
                if let idx = offlineQueue.firstIndex(where: { $0.id == id }) {
                    offlineQueue[idx].lastError = error.localizedDescription
                    saveOfflineQueue()
                }
            }
        }
    }

    func markSeen(_ id: UUID) {
        guard isPaired else { return }
        Task { _ = try? await raw("/v1/chats/\(id.uuidString)/seen", method: "POST", body: Data("{}".utf8)) }
    }

    /// Patches a single chat's summary in `chatList` immediately after a mutation or detail refresh
    /// returns fresh state, so Activity cards reflect `isRunning` and `queuedCount` right away.
    func applySummary(_ summary: Companion.ChatSummary) {
        guard var list = chatList else { return }
        var updated = false
        for g in list.groups.indices {
            if let idx = list.groups[g].chats.firstIndex(where: { $0.id == summary.id }) {
                if list.groups[g].chats[idx] != summary {
                    list.groups[g].chats[idx] = summary
                    updated = true
                }
            }
        }
        if updated { chatList = list }
    }

    /// `now` stops the agent and sends right away ("Send Now"); `queue` appends to the waiting queue even when idle;
    /// `sendNext` arms the newly queued message to auto-send as soon as the active turn finishes.
    func send(_ text: String, images: [Companion.Upload] = [], now: Bool = false, queue: Bool = false, sendNext: Bool = false, to id: UUID) async throws -> Companion.ChatDetail {
        await waitForPendingItemEdits(in: id)
        let usage = PromptUpload(bytes: images.reduce(0) { $0 + $1.data.count })
        if let warning = usage.warning { throw MobileError(message: warning) }
        let request = Companion.SendRequest(text: text, images: images.isEmpty ? nil : images, now: now ? true : nil,
                                            queue: queue ? true : nil, sendNext: sendNext ? true : nil)
        let body = try await Task.detached(priority: .userInitiated) { try request.encodedForUpload() }.value
        guard body.count < Companion.maxRequestBytes - 65_536 else {
            throw MobileError(message: "This message is too large. Send the text and attachments separately.")
        }
        let detail: Companion.ChatDetail = try await call("/v1/chats/\(id.uuidString)/messages", method: "POST", body: body)
        applySummary(detail.summary)
        return detail
    }

    func stop(_ id: UUID) async throws -> Companion.ChatDetail {
        let detail: Companion.ChatDetail = try await call("/v1/chats/\(id.uuidString)/stop", method: "POST", body: Data("{}".utf8))
        applySummary(detail.summary)
        return detail
    }

    func retryRateLimit(_ offer: Companion.RateLimitRetry, in chat: UUID) async throws -> Companion.ChatDetail {
        try await call("/v1/chats/\(chat.uuidString)/retry-rate-limit", method: "POST", body: try JSONEncoder().encode(offer))
    }

    func restart(_ id: UUID) async throws -> Companion.ChatDetail {
        try await call("/v1/chats/\(id.uuidString)/restart", method: "POST", body: Data("{}".utf8))
    }

    /// "approved", "approvedForSession", or "denied".
    func decide(_ decision: String, item: UUID, in chat: UUID) async throws -> Companion.ChatDetail {
        let body = try JSONEncoder().encode(Companion.DecisionRequest(decision: decision))
        return try await call("/v1/chats/\(chat.uuidString)/approvals/\(item.uuidString)", method: "POST", body: body)
    }

    /// nil skips the questions.
    func answer(_ answers: [String: [String]]?, item: UUID, in chat: UUID) async throws -> Companion.ChatDetail {
        let body = try JSONEncoder().encode(Companion.AnswersRequest(answers: answers))
        return try await call("/v1/chats/\(chat.uuidString)/answers/\(item.uuidString)", method: "POST", body: body)
    }

    // MARK: Chat settings and management

    /// `desk`: put it on the Desk, a task named from its first message, with an optional combined goal.
    func newChat(in studio: UUID?, hub: UUID? = nil, spaceFolder: String? = nil, backend: String?, preset: UUID? = nil, settings: Companion.SettingsRequest? = nil, title: String? = nil,
                 desk: Bool = false, deskGoal: String? = nil) async throws -> Companion.ChatDetail {
        let trimmedGoal = deskGoal?.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = try JSONEncoder().encode(Companion.NewChatRequest(studio: studio, hub: hub, spaceFolder: spaceFolder, backend: backend, preset: preset, settings: settings, title: title,
                                                                     desk: desk ? true : nil,
                                                                     deskGoal: desk && trimmedGoal?.isEmpty == false ? trimmedGoal : nil))
        return try await call("/v1/chats", method: "POST", body: body)
    }

    /// What a new chat would start with, given the choices so far (nothing is created).
    /// `project`: as a new Sidechat of that project's session would start. `chat`: what that
    /// session would run on with the choices instead (the Desk's Continue); it isn't changed.
    func newChatOptions(_ picks: Companion.SettingsRequest, studio: UUID?, project: UUID? = nil, chat: UUID? = nil) async throws -> Companion.ChatOptions {
        var query = URLComponents()
        query.queryItems = [("backend", picks.backend), ("model", picks.model), ("effort", picks.effort), ("mode", picks.mode),
                            ("preset", picks.preset?.uuidString), ("fastMode", picks.fastMode.map { $0 ? "true" : "false" }),
                            ("openModel", picks.openModel), ("bedrockModel", picks.bedrockModel), ("studio", studio?.uuidString), ("project", project?.uuidString),
                            ("chat", chat?.uuidString)]
            .compactMap { name, value in value.map { URLQueryItem(name: name, value: $0) } }
        return try await call("/v1/new-chat-options" + (query.percentEncodedQuery.map { "?" + $0 } ?? ""))
    }

    func change(_ settings: Companion.SettingsRequest, in chat: UUID) async throws -> Companion.ChatDetail {
        try await call("/v1/chats/\(chat.uuidString)/settings", method: "POST", body: try JSONEncoder().encode(settings))
    }

    func rename(_ chat: UUID, to title: String) async throws -> Companion.ChatDetail {
        try await call("/v1/chats/\(chat.uuidString)/rename", method: "POST", body: try JSONEncoder().encode(Companion.RenameRequest(title: title)))
    }

    /// Pin to Top (on the Mac too), or unpin; the list reloads with the new order.
    func setPinned(_ chat: UUID, _ pinned: Bool) async throws {
        let _: Companion.ChatDetail = try await call("/v1/chats/\(chat.uuidString)/pin", method: "POST", body: try JSONEncoder().encode(Companion.PinRequest(pinned: pinned)))
        await loadChats(force: true)
    }

    func usage(refresh: Bool = false) async throws -> Companion.Usage {
        let pairing = pairingID
        let result: Companion.Usage = try await call("/v1/usage" + (refresh ? "?refresh=1" : ""))
        guard !Task.isCancelled, pairingID == pairing, isPaired else { throw CancellationError() }
        widgetUsageChecked = Date()
        if hostID == nil { MobileWidgetSync.updateUsage(result, at: widgetUsageChecked) }
        return result
    }


    /// Saved secrets metadata from the Mac (values stay in Keychain and are never returned).
    func secrets() async throws -> Companion.SecretsResponse {
        try await call("/v1/secrets")
    }

    /// Creates or updates a secret on the Mac's Keychain via the background service.
    func saveSecret(_ request: Companion.SecretSaveRequest) async throws -> Companion.SecretsResponse {
        try await call("/v1/secrets", method: "POST", body: try Companion.encoder.encode(request))
    }

    /// Removes a secret from the Mac's Keychain.
    func deleteSecret(_ id: UUID) async throws -> Companion.SecretsResponse {
        try await call("/v1/secrets/\(id.uuidString)", method: "DELETE")
    }

    private func refreshWidgetUsage() {
        guard hostID == nil, Flavor.current.appGroup != nil, widgetUsageTask == nil,
              Date().timeIntervalSince(widgetUsageChecked) >= 60 else { return }
        widgetUsageChecked = Date()
        let pairing = pairingID
        widgetUsageTask = Task { [weak self] in
            guard let self else { return }
            defer { if pairingID == pairing { widgetUsageTask = nil } }
            _ = try? await usage()
        }
    }

    private func resetWidgetUsage() {
        showingUsage = false
        showingAgentBrowser = false
        if hosts?.agentBrowserStore === self { hosts?.dismissAgentBrowser() }
        pairingID = UUID()
        hostColors = nil
        widgetUsageTask?.cancel()
        widgetUsageTask = nil
        widgetUsageChecked = .distantPast
        if hostID == nil { MobileWidgetSync.clear() }
    }

    func setBrief(_ chat: UUID, to brief: String) async throws -> Companion.ChatDetail {
        try await call("/v1/chats/\(chat.uuidString)/brief", method: "POST", body: try JSONEncoder().encode(Companion.BriefRequest(brief: brief)))
    }

    func editItem(_ itemID: UUID, in chat: UUID, text: String) async throws -> Companion.ChatDetail {
        let result: Companion.ChatDetail = try await call(
            "/v1/chats/\(chat.uuidString)/items/\(itemID.uuidString)",
            method: "POST",
            body: try JSONEncoder().encode(Companion.EditItemRequest(text: text))
        )
        transcripts.save(result)
        return result
    }

    /// Starts an inline item edit and registers its task synchronously so any immediate send
    /// waits for the edited draft to be recorded on the Mac before starting the next turn.
    func submitItemEdit(_ itemID: UUID, in chat: UUID, text: String, onResult: @escaping (Result<Companion.ChatDetail, Error>) -> Void) {
        let previous = pendingItemEdits[chat]
        let task = Task<Void, Never> {
            _ = await previous?.value
            do {
                let result = try await editItem(itemID, in: chat, text: text)
                onResult(.success(result))
            } catch {
                onResult(.failure(error))
            }
        }
        pendingItemEdits[chat] = task
    }

    func waitForPendingItemEdits(in chat: UUID) async {
        while let task = pendingItemEdits[chat] {
            await task.value
            if pendingItemEdits[chat] == task {
                pendingItemEdits.removeValue(forKey: chat)
            }
        }
    }

    func promotionOptions(_ chat: UUID) async throws -> Companion.PromotionOptions {
        try await call("/v1/chats/\(chat.uuidString)/organization")
    }

    func promote(_ chat: UUID, using request: Companion.PromotionRequest) async throws -> Companion.ChatDetail {
        let result: Companion.ChatDetail = try await call("/v1/chats/\(chat.uuidString)/promote", method: "POST", body: try JSONEncoder().encode(request))
        await loadChats(force: true)
        return result
    }

    func projectFolders(at path: String?) async throws -> Companion.ProjectFolders {
        var query = URLComponents()
        if let path { query.queryItems = [URLQueryItem(name: "path", value: path)] }
        return try await call("/v1/project-folders" + (query.percentEncodedQuery.map { "?" + $0 } ?? ""))
    }

    /// Archived sessions, newest first, with `query`'s words in the title, project or latest line.
    func archivedChats(matching query: String) async throws -> [Companion.ChatSummary] {
        let q = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed.subtracting(CharacterSet(charactersIn: "&=+"))) ?? ""
        return try await call("/v1/archived?q=" + q)
    }

    func setArchived(_ archived: Bool, chat: UUID) async throws -> Companion.ChatDetail {
        try await call("/v1/chats/\(chat.uuidString)/\(archived ? "archive" : "unarchive")", method: "POST", body: Data("{}".utf8))
    }

    func deleteChat(_ chat: UUID) async throws {
        _ = try await raw("/v1/chats/\(chat.uuidString)", method: "DELETE")
    }

    /// Sends a task from `chat` to the other agent; returns the new sidequest.
    func sidequest(from chat: UUID, task: String) async throws -> Companion.ChatDetail {
        let result: Companion.ChatDetail = try await call("/v1/chats/\(chat.uuidString)/sidequest", method: "POST",
                                                          body: try JSONEncoder().encode(Companion.SidequestRequest(task: task)))
        await loadChats()
        return result
    }

    func fork(_ chat: UUID) async throws -> Companion.ChatDetail {
        try await call("/v1/chats/\(chat.uuidString)/fork", method: "POST", body: Data("{}".utf8))
    }

    func clearGeminiMedia(_ chat: UUID) async throws -> Companion.ChatDetail {
        try await call("/v1/chats/\(chat.uuidString)/clear-gemini-media", method: "POST", body: Data("{}".utf8))
    }

    func startSidechat(of chat: UUID, title: String) async throws -> Companion.ChatDetail {
        // The named creation route uses the same parent and inherited settings,
        // and saves the title before returning the new thread.
        let request = Companion.NewChatRequest(project: chat, title: title)
        let result: Companion.ChatDetail = try await call("/v1/chats", method: "POST", body: JSONEncoder().encode(request))
        await loadChats()
        return result
    }

    /// Opens an app, file, or Shortcut pin on the Mac.
    func openOnMac(_ pin: Companion.Pin) async throws {
        _ = try await raw("/v1/pins/\(pin.id.uuidString)/open", method: "POST", body: Data("{}".utf8))
    }

    func setInstructions(_ text: String, studio: UUID) async throws {
        chatList = try await call("/v1/studios/\(studio.uuidString)/instructions", method: "POST",
                                  body: try JSONEncoder().encode(Companion.InstructionsRequest(text: text)))
    }

    func sendQueuedNow(_ item: UUID, in chat: UUID) async throws -> Companion.ChatDetail {
        await waitForPendingItemEdits(in: chat)
        let detail: Companion.ChatDetail = try await call("/v1/chats/\(chat.uuidString)/queued/\(item.uuidString)/now", method: "POST", body: Data("{}".utf8))
        applySummary(detail.summary)
        return detail
    }

    func toggleSendNext(_ item: UUID, in chat: UUID) async throws -> Companion.ChatDetail {
        let detail: Companion.ChatDetail = try await call("/v1/chats/\(chat.uuidString)/queued/\(item.uuidString)/next", method: "POST", body: Data("{}".utf8))
        applySummary(detail.summary)
        return detail
    }

    func setAutoResumeQueued(_ enabled: Bool, in chat: UUID) async throws -> Companion.ChatDetail {
        let body = try JSONEncoder().encode(Companion.AutoResumeRequest(enabled: enabled))
        let detail: Companion.ChatDetail = try await call("/v1/chats/\(chat.uuidString)/queued/auto-resume", method: "POST", body: body)
        applySummary(detail.summary)
        return detail
    }

    func setAllQueuedAutoSend(_ selected: Bool, in chat: UUID) async throws -> Companion.ChatDetail {
        let body = try JSONEncoder().encode(Companion.QueuedSelectAllRequest(selected: selected))
        let detail: Companion.ChatDetail = try await call("/v1/chats/\(chat.uuidString)/queued/select-all", method: "POST", body: body)
        applySummary(detail.summary)
        return detail
    }

    func reorderQueued(_ itemIDs: [UUID], in chat: UUID) async throws -> Companion.ChatDetail {
        let body = try JSONEncoder().encode(Companion.QueuedReorderRequest(itemIDs: itemIDs))
        let detail: Companion.ChatDetail = try await call("/v1/chats/\(chat.uuidString)/queued/reorder", method: "POST", body: body)
        applySummary(detail.summary)
        return detail
    }

    func removeQueued(_ item: UUID, in chat: UUID) async throws -> Companion.ChatDetail {
        let detail: Companion.ChatDetail = try await call("/v1/chats/\(chat.uuidString)/queued/\(item.uuidString)", method: "DELETE")
        applySummary(detail.summary)
        return detail
    }

    func sendAllQueued(in chat: UUID) async throws -> Companion.ChatDetail {
        await waitForPendingItemEdits(in: chat)
        let detail: Companion.ChatDetail = try await call("/v1/chats/\(chat.uuidString)/queued/send-all", method: "POST", body: Data("{}".utf8))
        applySummary(detail.summary)
        return detail
    }

    func clearAllQueued(in chat: UUID) async throws -> Companion.ChatDetail {
        let detail: Companion.ChatDetail = try await call("/v1/chats/\(chat.uuidString)/queued", method: "DELETE")
        applySummary(detail.summary)
        return detail
    }

    /// A project's logo/icon, small, for its card or row (kept on this phone: MobileImageCache).
    static func projectIconCacheKey(chat: UUID, key: String) -> String {
        "project-icon|\(chat.uuidString)|\(key)"
    }

    func projectIcon(_ revision: String, in chat: UUID) async throws -> UIImage? {
        let key = Self.projectIconCacheKey(chat: chat, key: revision)
        if let image = await imageCache.loadImage(key) { return image }
        try await MobileImageGate.shared.acquire()
        let data: Data
        do {
            data = try await raw("/v1/chats/\(chat.uuidString)/project-icon")
        } catch {
            await MobileImageGate.shared.release()
            throw error
        }
        await MobileImageGate.shared.release()
        return await imageCache.store(data, as: key)
    }

    /// A chat's newest image, small, for its card (kept on this phone: MobileImageCache).
    func thumbnail(_ file: Companion.File, in chat: UUID) async throws -> UIImage? {
        let key = MobileImageCache.key(chat: chat, file: file, size: "thumb")
        if let image = await imageCache.loadImage(key) { return image }
        try await MobileImageGate.shared.acquire()
        let data: Data
        do {
            data = try await raw("/v1/chats/\(chat.uuidString)/thumbnail/\(file.id.uuidString)")
        } catch {
            await MobileImageGate.shared.release()
            throw error
        }
        await MobileImageGate.shared.release()
        return await imageCache.store(data, as: key)
    }

    /// An image in a chat: at most `maxPixels` on its longer side for showing in the chat
    /// (the Mac sends it resized), or the original (nil) to view, mark up or copy. Kept on
    /// this phone, so it isn't fetched again.
    func image(_ file: Companion.File, in chat: UUID, maxPixels: Int? = nil,
               progress: (@MainActor @Sendable (_ received: Int64, _ expected: Int64) -> Void)? = nil) async throws -> UIImage? {
        let key = MobileImageCache.key(chat: chat, file: file, size: maxPixels.map(String.init) ?? "full")
        if let image = await imageCache.loadImage(key) { return image }
        // A larger cached copy (full or single-column 960px) serves any smaller size locally.
        if let maxPixels {
            if let original = await imageCache.loadImage(MobileImageCache.key(chat: chat, file: file, size: "full"), maxPixels: maxPixels) {
                return original
            }
            if maxPixels < MobileSharedMedia.singleDisplayPixels,
               let large = await imageCache.loadImage(MobileImageCache.key(chat: chat, file: file, size: String(MobileSharedMedia.singleDisplayPixels)), maxPixels: maxPixels) {
                return large
            }
        }
        // If a chat-level batch prefetch is already downloading this exact image, join it
        // instead of opening a second TCP connection.
        if let existing = inFlightBatchItems[key], let bytes = await existing.value {
            try Task.checkCancellation()
            if let decoded = await imageCache.store(bytes, as: key) { return decoded }
        }
        try await MobileImageGate.shared.acquire()
        let data: Data
        do {
            let query = maxPixels.map { "?max=\($0)" } ?? ""
            data = try await raw("/v1/chats/\(chat.uuidString)/files/\(file.id.uuidString)" + query, progress: progress)
        } catch {
            await MobileImageGate.shared.release()
            throw error
        }
        await MobileImageGate.shared.release()
        return await imageCache.store(data, as: key)
    }

    // MARK: Remote Agent Browser (proxied through Mac chatterboxd)

    struct BrowserFrameResult: Sendable {
        var image: UIImage?
        var seq: Int
        var viewportWidth: Int
        var viewportHeight: Int
        var tabID: String? = nil
    }

    func browserLibrary(_ request: BrowserLibrary.Request) async throws -> BrowserLibrary {
        try await call("/v1/browser/library", method: "POST", body: try Companion.encoder.encode(request))
    }

    func browserStatus(chat: UUID? = nil) async throws -> Companion.BrowserStatus {
        let path = chat.map { "/v1/browser/status?chat=\($0.uuidString)" } ?? "/v1/browser/status"
        return try await call(path)
    }

    func browserStart(url: String? = nil, chat: UUID? = nil) async throws -> Companion.BrowserStatus {
        try await call("/v1/browser/start", method: "POST", body: try Companion.encoder.encode(Companion.BrowserStartRequest(url: url, chatID: chat?.uuidString)))
    }

    func browserDetach() async {
        _ = try? await raw("/v1/browser/detach", method: "POST", body: Data("{}".utf8))
    }

    @discardableResult
    func browserSetViewport(_ request: Companion.BrowserViewportRequest) async throws -> Companion.BrowserActionResponse {
        try await call("/v1/browser/viewport", method: "POST", body: try Companion.encoder.encode(request))
    }

    @discardableResult
    func browserAction(_ action: Companion.BrowserActionRequest) async throws -> Companion.BrowserActionResponse {
        try await call("/v1/browser/action", method: "POST", body: try Companion.encoder.encode(action))
    }

    @discardableResult
    func browserSaveSecret(_ request: Companion.BrowserSaveSecretRequest) async throws -> Companion.BrowserActionResponse {
        try await call("/v1/browser/save-secret", method: "POST", body: try Companion.encoder.encode(request))
    }

    @discardableResult
    func browserDismissSecret(_ request: Companion.BrowserDismissSecretRequest) async throws -> Companion.BrowserActionResponse {
        try await call("/v1/browser/dismiss-secret", method: "POST", body: try Companion.encoder.encode(request))
    }

    /// Long-polls `/v1/browser/frame`: returns the new JPEG frame + sequence/viewport on 200,
    /// or `image == nil` on 204 (static page unchanged). Uses the current Mac host with failover.
    func browserFrame(after seq: Int, tab: String?) async throws -> BrowserFrameResult {
        guard let connection, let token else { throw MobileError(message: "Pair with your Mac first.") }
        var path = "/v1/browser/frame?after=\(seq)"
        if let tab, let enc = tab.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            path += "&tab=\(enc)"
        }
        var lastError: Error?
        for host in routes(connection) {
            let req = request(host: host, path: path, method: "GET", body: nil, token: token)
            do {
                let (data, response) = try await companionSession.data(for: req)
                guard let http = response as? HTTPURLResponse else { continue }
                if http.statusCode == 401 {
                    if self.token == token { forget() }
                    throw MobileError(message: "This device was removed from Chatterbox on the Mac. Pair it again.")
                }
                lastAnswered = (host, Date())
                if host != connection.hosts.first { moveToFront(host) }
                if problem != nil { problem = nil }
                let nextSeq = http.value(forHTTPHeaderField: "X-Frame-Seq").flatMap(Int.init) ?? seq
                let vw = http.value(forHTTPHeaderField: "X-Viewport-Width").flatMap(Int.init) ?? 1440
                let vh = http.value(forHTTPHeaderField: "X-Viewport-Height").flatMap(Int.init) ?? 960
                let returnedTab = http.value(forHTTPHeaderField: "X-Tab-ID")
                if http.statusCode == 204 {
                    return BrowserFrameResult(image: nil, seq: nextSeq, viewportWidth: vw, viewportHeight: vh, tabID: returnedTab)
                }
                try checkStatus(data, response)
                let decoded = await Task.detached(priority: .userInitiated) { () -> UIImage? in
                    guard let image = UIImage(data: data) else { return nil }
                    return image.preparingForDisplay() ?? image
                }.value
                return BrowserFrameResult(image: decoded, seq: nextSeq, viewportWidth: vw, viewportHeight: vh, tabID: returnedTab)
            } catch let err as MobileError {
                throw err
            } catch {
                try Task.checkCancellation()
                lastError = error
            }
        }
        throw lastError ?? MobileError(message: "Can't reach \(connection.macName).")
    }

    // MARK: Project issue boards (plans/project-issues.md, I3)

    /// The board of the project `chat` belongs to.
    func issueBoard(chat: UUID) async throws -> Companion.IssueBoard {
        try await call("/v1/issues?chat=\(chat.uuidString)")
    }

    /// An action on the board (add, update, attach, delete, unlink, start), with the socket's
    /// body; answers the raw reply (the board, the new issue, or a started thread's detail).
    @discardableResult
    func issueAction(_ body: [String: Any]) async throws -> Data {
        try await raw("/v1/issues", method: "POST", body: try JSONSerialization.data(withJSONObject: body))
    }

    /// An issue's attached picture, from the Mac.
    func issueImage(_ attachment: Companion.IssueAttachment) async throws -> UIImage? {
        let key = "issue|" + attachment.path
        if let image = await imageCache.loadImage(key) { return image }
        let path = attachment.path.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed.subtracting(CharacterSet(charactersIn: "&=+"))) ?? attachment.path
        return await imageCache.store(try await raw("/v1/issues/attachment?path=" + path), as: key)
    }

    func file(_ file: Companion.File, in chat: UUID) async throws -> Data {
        try await raw("/v1/chats/\(chat.uuidString)/files/\(file.id.uuidString)")
    }

    /// Writes the network response to disk, then atomically installs a validated local PDF.
    func downloadPDF(_ file: Companion.File, in chat: UUID,
                     progress: @escaping @MainActor @Sendable (Int64, Int64) -> Void) async throws -> MobilePDFCache.Entry {
        let hostID = self.hostID
        return try await downloadFile(file, in: chat, progress: progress) { url in
            try MobilePDFCache.save(url, file: file, chat: chat, hostID: hostID)
        }
    }

    /// All original files use the same paired routes, progress and cancellation as PDFs.
    /// Consume the session's temporary file before URLSession cleanup, without buffering it in RAM.
    func downloadFile<Result: Sendable>(_ file: Companion.File, in chat: UUID,
                     progress: @escaping @MainActor @Sendable (Int64, Int64) -> Void,
                     consume: @escaping @Sendable (URL) throws -> Result) async throws -> Result {
        guard let connection, let token else { throw MobileError(message: "Pair this device with your Mac to download the file.") }
        var lastError: Error = MobileError(message: "Couldn't reach \(connection.macName).")
        for host in routes(connection) {
            try Task.checkCancellation()
            do {
                var req = request(host: host, path: "/v1/chats/\(chat.uuidString)/files/\(file.id.uuidString)", method: "GET", body: nil, token: token)
                req.timeoutInterval = 120
                let (temporary, response) = try await companionSession.download(for: req, delegate: PDFDownloadProgress(update: progress))
                defer { try? FileManager.default.removeItem(at: temporary) }
                if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                    if http.statusCode == 401, self.token == token { forget() }
                    let handle = try? FileHandle(forReadingFrom: temporary)
                    let data = (try? handle?.read(upToCount: 65_536)) ?? Data()
                    try? handle?.close()
                    try checkStatus(data, response)
                }
                try Task.checkCancellation()
                let entry = try await Task.detached { try consume(temporary) }.value
                if host != connection.hosts.first { moveToFront(host) }
                return entry
            } catch let error as MobileError { throw error }
            catch {
                try Task.checkCancellation()
                lastError = error
            }
        }
        throw MobileError(message: "Couldn't download from \(connection.macName). Check that your Mac is awake and reachable. \(lastError.localizedDescription)")
    }

    // MARK: The Desk (plans/front-desk.md)

    /// The Desk as last fetched or changed here; nil until the Mac first answers.
    private(set) var latestDesk: Companion.Desk?
    /// Bumped when a Desk change starts and ends: a read that overlapped one may be older
    /// than the change's own answer, so it doesn't replace it.
    @ObservationIgnored private var deskChanges = 0

    @discardableResult
    func desk() async throws -> Companion.Desk {
        let before = deskChanges
        let fresh: Companion.Desk = try await call("/v1/desk")
        if before == deskChanges || latestDesk == nil { latestDesk = fresh }
        return latestDesk ?? fresh
    }

    /// Puts a request on the Desk; the answer shows where the Desk proposes it goes.
    @discardableResult
    func addToDesk(_ text: String, source: String = "you", place: String? = nil, placeID: UUID? = nil, placeKind: String? = nil, note: String? = nil, goal: String? = nil) async throws -> Companion.Desk {
        let trimmedGoal = goal?.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = try JSONEncoder().encode(Companion.DeskAddRequest(text: text, source: source, place: place, placeID: placeID, placeKind: placeKind, note: note, goal: trimmedGoal?.isEmpty == false ? trimmedGoal : nil))
        return try await changeDesk { try await self.call("/v1/desk", method: "POST", body: body) }
    }

    /// Persists a Studio or project tag on an open Desk task (To do or On hold).
    @discardableResult
    func setDeskPlace(_ task: UUID, place: Companion.DeskPlace) async throws -> Companion.Desk {
        let body = try JSONEncoder().encode(place)
        return try await changeDesk { try await self.call("/v1/desk/\(task.uuidString)/place", method: "POST", body: body) }
    }

    /// Saves or clears the combined goal on an open Desk task.
    @discardableResult
    func setDeskGoal(_ task: UUID, goal: String?) async throws -> Companion.Desk {
        let cleaned = goal?.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = try JSONEncoder().encode(Companion.DeskGoalRequest(goal: cleaned?.isEmpty == false ? cleaned : nil))
        return try await changeDesk { try await self.call("/v1/desk/\(task.uuidString)/goal", method: "POST", body: body) }
    }

    /// Starts a request where it was proposed, or in `body.place` instead, on the model chosen;
    /// or, with `body.continueChat`, sends it to that session. Returns the session it went to.
    func startDesk(_ request: UUID, _ start: Companion.DeskStartRequest = .init()) async throws -> Companion.ChatDetail {
        let body = try JSONEncoder().encode(start)
        deskChanges += 1
        defer { deskChanges += 1 }
        let started: Companion.ChatDetail = try await call("/v1/desk/\(request.uuidString)/start", method: "POST", body: body)
        latestDesk?.incoming.removeAll { $0.id == request }
        return started
    }

    /// Done outside Chatterbox: straight to Done, no thread.
    @discardableResult
    func markDeskDone(_ request: UUID) async throws -> Companion.Desk {
        try await changeDesk { try await self.call("/v1/desk/\(request.uuidString)/done", method: "POST", body: Data("{}".utf8)) }
    }

    @discardableResult
    func ignoreDesk(_ request: UUID) async throws -> Companion.Desk {
        try await changeDesk { try await self.call("/v1/desk/\(request.uuidString)/ignore", method: "POST", body: Data("{}".utf8)) }
    }

    /// Silence: takes one waiting thing off the Desk, on every device, without answering it.
    /// A reply's id is its session's, so what it asks goes along to say which reply.
    @discardableResult
    func silenceDesk(_ item: Companion.DeskWaiting) async throws -> Companion.Desk {
        let body = try JSONEncoder().encode(Companion.DeskSilenceRequest(chatID: item.chatID, id: item.id, text: item.text))
        return try await changeDesk { try await self.call("/v1/desk/silence", method: "POST", body: body) }
    }

    /// Unsilences: back on the Desk, on every device (Undo, and the silenced list). An older Mac
    /// answers 404.
    @discardableResult
    func unsilenceDesk(_ item: Companion.DeskWaiting) async throws -> Companion.Desk {
        let body = try JSONEncoder().encode(Companion.DeskSilenceRequest(chatID: item.chatID, id: item.id, text: item.text))
        return try await changeDesk { try await self.call("/v1/desk/unsilence", method: "POST", body: body) }
    }

    /// Silences a session Review: off the board until something new happens in it.
    @discardableResult
    func silenceDesk(_ ready: Companion.DeskReady) async throws -> Companion.Desk {
        let body = try JSONEncoder().encode(Companion.DeskSilenceRequest(chatID: ready.id, id: ready.id, text: ready.text))
        return try await changeDesk { try await self.call("/v1/desk/silence", method: "POST", body: body) }
    }

    /// Write-back (plans/source-linked-tasks.md): the Mac asks an agent to make the change a
    /// card offers in the task's source (ClickUp, or draft the email reply). Answers the session.
    func writeBackDesk(_ task: UUID) async throws -> Companion.ChatDetail {
        deskChanges += 1
        defer { deskChanges += 1 }
        return try await call("/v1/desk/\(task.uuidString)/writeback", method: "POST", body: Data("{}".utf8))
    }

    /// Sync: the Mac asks an agent to check email and ClickUp just for this task. Answers the session.
    func syncDeskTask(_ id: UUID) async throws -> Companion.ChatDetail {
        deskChanges += 1
        defer { deskChanges += 1 }
        return try await call("/v1/desk/\(id.uuidString)/sync", method: "POST", body: Data("{}".utf8))
    }

    /// Mark complete: the Mac archives the session and lists it in Done.
    @discardableResult
    func completeDesk(_ chat: UUID) async throws -> Companion.Desk {
        let body = try JSONEncoder().encode(Companion.DeskSessionRequest(chatID: chat))
        return try await changeDesk { try await self.call("/v1/desk/complete", method: "POST", body: body) }
    }

    /// Reopen: unarchives a session marked complete.
    @discardableResult
    func reopenDesk(_ chat: UUID) async throws -> Companion.Desk {
        let body = try JSONEncoder().encode(Companion.DeskSessionRequest(chatID: chat))
        return try await changeDesk { try await self.call("/v1/desk/reopen", method: "POST", body: body) }
    }

    /// Dismiss a single card from Done without touching its archived session.
    @discardableResult
    func dismissDeskDone(_ id: UUID) async throws -> Companion.Desk {
        let body = try JSONEncoder().encode(Companion.DeskSessionRequest(chatID: id))
        return try await changeDesk { try await self.call("/v1/desk/dismiss-done", method: "POST", body: body) }
    }

    /// Dismiss all cards in Done (or only the listed IDs) without touching their archived sessions.
    @discardableResult
    func clearDeskDone(_ ids: [UUID]? = nil) async throws -> Companion.Desk {
        let body = try JSONEncoder().encode(Companion.DeskClearDoneRequest(ids: ids))
        return try await changeDesk { try await self.call("/v1/desk/clear-done", method: "POST", body: body) }
    }

    /// Sessions already in `place` (else where it was proposed) that look like the same work,
    /// best first. An older Mac has none to offer.
    func deskThreads(_ request: UUID, place: Companion.DeskPlace? = nil) async throws -> [Companion.DeskThread] {
        let wanted = place.map { $0.kind == "loose" ? "loose" : $0.id?.uuidString ?? "loose" }
        return try await call("/v1/desk/\(request.uuidString)/threads" + (wanted.map { "?place=" + $0 } ?? ""))
    }

    /// Link a thread's choices: every open thread in `place`, best matches first, each with the
    /// task it already carries.
    func deskAllThreads(_ request: UUID, place: Companion.DeskPlace) async throws -> [Companion.DeskThread] {
        let wanted = place.kind == "loose" ? "loose" : place.id?.uuidString ?? "loose"
        return try await call("/v1/desk/\(request.uuidString)/threads?place=\(wanted)&all=1")
    }

    // MARK: Tasks and work threads (plans/work-threads.md)

    /// Link a thread to a task. A thread carrying another open task answers 409 unless
    /// `replace` (that task goes back to To do).
    @discardableResult
    func linkDesk(_ task: UUID, to chat: UUID, replace: Bool = false) async throws -> Companion.Desk {
        let body = try JSONEncoder().encode(Companion.DeskLinkRequest(chatID: chat, replace: replace ? true : nil))
        return try await changeDesk { try await self.call("/v1/desk/\(task.uuidString)/link", method: "POST", body: body) }
    }

    @discardableResult
    func holdDesk(_ task: UUID, resume: Bool = false, waiting: Bool = false) async throws -> Companion.Desk {
        let action = resume ? "resume" : "hold"
        // Waiting for someone's response is a reason on the hold.
        let body = Data((waiting && !resume ? #"{"reason":"response"}"# : "{}").utf8)
        return try await changeDesk { try await self.call("/v1/desk/\(task.uuidString)/\(action)", method: "POST", body: body) }
    }

    /// Unlink: the task goes back to To do.
    @discardableResult
    func unlinkDesk(_ task: UUID) async throws -> Companion.Desk {
        try await changeDesk { try await self.call("/v1/desk/\(task.uuidString)/unlink", method: "POST", body: Data("{}".utf8)) }
    }

    /// Show on the Desk: a session without a task, its questions in Needs you (or off again).
    @discardableResult
    func followDesk(_ chat: UUID, _ on: Bool) async throws -> Companion.Desk {
        let body = try JSONEncoder().encode(Companion.DeskSessionRequest(chatID: chat))
        return try await changeDesk { try await self.call("/v1/desk/\(on ? "follow" : "unfollow")", method: "POST", body: body) }
    }

    /// Make this a task: a new task, already linked to the thread.
    @discardableResult
    func makeTask(_ chat: UUID, text: String? = nil) async throws -> Companion.Desk {
        let body = try JSONEncoder().encode(Companion.DeskTaskRequest(chatID: chat, text: text))
        return try await changeDesk { try await self.call("/v1/desk/task", method: "POST", body: body) }
    }

    /// A work thread from `chat` (its front thread), started with the brief; returns it.
    /// A work thread waiting while the Mac is under pressure: start it anyway.
    func startHeldWork(_ chat: UUID) async throws -> Companion.ChatDetail {
        let work: Companion.ChatDetail = try await call("/v1/chats/\(chat.uuidString)/work/start-now", method: "POST", body: Data("{}".utf8))
        await loadChats()
        return work
    }

    func startWork(from chat: UUID, _ request: Companion.WorkStartRequest) async throws -> Companion.ChatDetail {
        let work: Companion.ChatDetail = try await call("/v1/chats/\(chat.uuidString)/work", method: "POST", body: try JSONEncoder().encode(request))
        await loadChats()
        _ = try? await desk()
        return work
    }

    /// Where Desk work can go: Studios and projects, each with what belongs there.
    func deskPlaces() async throws -> [Companion.DeskPlace] {
        try await call("/v1/desk/places")
    }

    private func changeDesk(_ send: () async throws -> Companion.Desk) async throws -> Companion.Desk {
        deskChanges += 1
        defer { deskChanges += 1 }
        let fresh = try await send()
        latestDesk = fresh
        return fresh
    }

    // MARK: Automations

    func checkDeskSources() async throws {
        let fresh: Companion.Desk = try await call("/v1/desk/check-sources", method: "POST", body: Data("{}".utf8))
        latestDesk = fresh
    }

    // MARK: Desk Agents

    @discardableResult
    func createDeskAgent(_ request: Companion.DeskAgentCreateRequest) async throws -> Companion.Desk {
        let body = try Companion.encoder.encode(request)
        return try await changeDesk { try await self.call("/v1/desk/agents", method: "POST", body: body) }
    }

    @discardableResult
    func updateDeskAgent(_ id: UUID, _ request: Companion.DeskAgentUpdateRequest) async throws -> Companion.Desk {
        let body = try Companion.encoder.encode(request)
        return try await changeDesk { try await self.call("/v1/desk/agents/\(id.uuidString)", method: "POST", body: body) }
    }

    @discardableResult
    func deleteDeskAgent(_ id: UUID) async throws -> Companion.Desk {
        try await changeDesk { try await self.call("/v1/desk/agents/\(id.uuidString)", method: "DELETE") }
    }

    func loadSkills() async {
        guard connection != nil else { return }
        if let loaded: [Companion.SkillSummary] = try? await call("/v1/skills") {
            skills = loaded
        }
    }

    @discardableResult
    func runDeskAgent(_ id: UUID, automationID: UUID? = nil, skillID: String? = nil) async throws -> Companion.Desk {
        var dict: [String: String] = [:]
        if let automationID { dict["automationID"] = automationID.uuidString }
        if let skillID, !skillID.isEmpty { dict["skillID"] = skillID }
        let body = try JSONEncoder().encode(dict)
        return try await changeDesk { try await self.call("/v1/desk/agents/\(id.uuidString)/run", method: "POST", body: body) }
    }

    @discardableResult
    func checkDeskAgentWatchers(_ id: UUID, watcherID: UUID? = nil) async throws -> Companion.Desk {
        var dict: [String: String] = [:]
        if let watcherID { dict["watcherID"] = watcherID.uuidString }
        let body = try JSONEncoder().encode(dict)
        return try await changeDesk { try await self.call("/v1/desk/agents/\(id.uuidString)/watchers/check", method: "POST", body: body) }
    }

    @discardableResult
    func migrateDeskUSAA() async throws -> Companion.Desk {
        try await changeDesk { try await self.call("/v1/desk/agents/migrate-usaa", method: "POST", body: Data("{}".utf8)) }
    }

    func deskAgentMemory(_ id: UUID) async throws -> Companion.DeskAgentMemory {
        try await call("/v1/desk/agents/\(id.uuidString)/memory")
    }

    func writeDeskAgentMemory(_ id: UUID, path: String, content: String) async throws -> Companion.DeskAgentMemory {
        let body = try Companion.encoder.encode(Companion.DeskAgentMemoryWriteRequest(path: path, content: content))
        return try await call("/v1/desk/agents/\(id.uuidString)/memory", method: "POST", body: body)
    }

    static func agentAvatarCacheKey(id: UUID, updatedAt: Date?) -> String {
        "agent-avatar|\(id.uuidString)|\(Int((updatedAt?.timeIntervalSince1970 ?? 0).rounded()))"
    }

    func deskAgentAvatar(_ id: UUID, updatedAt: Date?) async -> UIImage? {
        guard updatedAt != nil else { return nil }
        let key = Self.agentAvatarCacheKey(id: id, updatedAt: updatedAt)
        if let cached = await imageCache.loadImage(key, maxPixels: 256) {
            return cached
        }
        guard let data = try? await raw("/v1/desk/agents/\(id.uuidString)/avatar") else { return nil }
        return await imageCache.store(data, as: key, maxPixels: 256)
    }

    @discardableResult
    func setDeskAgentAvatar(_ id: UUID, data: Data) async throws -> Companion.Desk {
        let body = try Companion.encoder.encode(Companion.DeskAgentAvatarRequest(data: data))
        return try await changeDesk { try await self.call("/v1/desk/agents/\(id.uuidString)/avatar", method: "POST", body: body) }
    }

    @discardableResult
    func deleteDeskAgentAvatar(_ id: UUID) async throws -> Companion.Desk {
        try await changeDesk { try await self.call("/v1/desk/agents/\(id.uuidString)/avatar", method: "DELETE") }
    }

    /// Every project's routines, the soonest to run first.
    func automations() async throws -> [Companion.AutomationRoutine] {
        try await call("/v1/automations")
    }

    /// Changes every day of a routine; the answer is the routine as it is now.
    func automationReportingSession(_ id: UUID) async throws -> UUID {
        let result: [String: String] = try await call("/v1/automations/\(id.uuidString)/session", method: "POST", body: Data("{}".utf8))
        guard let id = result["threadID"].flatMap(UUID.init(uuidString:)) else { throw URLError(.cannotParseResponse) }
        return id
    }

    func editAutomation(_ id: UUID, _ change: Companion.AutomationEdit) async throws -> Companion.AutomationRoutine {
        try await call("/v1/automations/\(id.uuidString)", method: "POST", body: try JSONEncoder().encode(change))
    }

    /// Runs a routine now, as Run Now on the Mac does; returns the run's session.
    func runAutomation(_ id: UUID) async throws -> Companion.ChatDetail {
        let run: Companion.ChatDetail = try await call("/v1/automations/\(id.uuidString)/run", method: "POST", body: Data("{}".utf8))
        await loadChats()
        return run
    }

    // MARK: - Plumbing

    private func call<T: Decodable & Sendable>(_ path: String, method: String = "GET", body: Data? = nil) async throws -> T {
        let data = try await raw(path, method: method, body: body)
        return try await CompanionRetry.decodeOffMain(T.self, data: data, method: method)
    }

    /// Tries each known address until one answers, and remembers the one that did.
    private func raw(_ path: String, method: String = "GET", body: Data? = nil,
                     progress: (@MainActor @Sendable (Int64, Int64) -> Void)? = nil) async throws -> Data {
        guard let connection, let token else { throw MobileError(message: "This device isn't paired.") }
        // Images and files wait up to a minute for an answer; check an address answers first,
        // unless it just did.
        let slow = Self.isSlowRead(path, method: method)
        let fresh = lastAnswered.flatMap { Date().timeIntervalSince($0.at) < 20 ? $0.host : nil }
        do {
            let result = try await CompanionRetry.load(hosts: routes(connection), method: method, request: { host, probe in
                request(host: host, path: probe ? "/v1/addresses" : path,
                        method: probe ? "GET" : method, body: probe ? nil : body, token: token)
            }, validate: { data, response in
                if let http = response as? HTTPURLResponse, http.statusCode == 401 {
                    if self.token == token { forget() }
                    throw MobileError(message: "This device was removed from Chatterbox on the Mac. Pair it again.")
                }
                try checkStatus(data, response)
            }, checkFirst: { slow && $0 != fresh }, send: { request in
                // The quick address check is not part of the image's byte count.
                guard let progress, request.url?.path != "/v1/addresses" else { return try await companionSession.data(for: request) }
                return try await companionSession.data(for: request, delegate: DownloadProgress(report: progress))
            })
            #if CHATTERBOX_RELAY
            guard self.token == token else { throw CancellationError() }
            if encryptedConnection && routes(connection).contains(result.host) {
                activeRoute = DevRoute.label(result.host)
            }
            #endif
            lastAnswered = (result.host, Date())
            if result.host != connection.hosts.first { moveToFront(result.host) }
            if problem != nil { problem = nil }
            if !offlineQueue.isEmpty, !flushingOfflineQueue, !path.hasSuffix("/messages") {
                Task { @MainActor [weak self] in await self?.flushOfflineQueue() }
            }
            return result.data
        } catch let error as MobileError {
            throw error
        } catch let error as CompanionRetry.Failure {
            throw MobileError(message: error.message)
        } catch {
            try Task.checkCancellation()
            #if CHATTERBOX_RELAY
            activeRoute = nil
            let away = hasInternetRelay ? "Check your internet connection and the Mac’s relay." :
                encryptedConnection ? "Keep both devices on the same local network." : "Away from home, check Tailscale."
            #else
            let away = connection.hosts.contains(where: Self.isTailscale)
                ? "Away from home, turn on Tailscale."
                : "Away from home, it needs Tailscale."
            #endif
            throw MobileError(message: "Can't reach \(connection.macName). Is it awake, with Chatterbox open? \(away)", isUnreachable: true)
        }
    }

    /// The address that last answered, and when: a slow read skips its quick check there.
    @ObservationIgnored private var lastAnswered: (host: String, at: Date)?

    /// Reads that may take a minute: images, thumbnails, files, an issue's picture.
    static func isSlowRead(_ path: String, method: String) -> Bool {
        method == "GET" && (path.contains("/files/") || path.contains("/thumbnail/") || path.hasPrefix("/v1/issues/attachment"))
    }

    private func request(host: String, path: String, method: String, body: Data?, token: String?, secure: Bool = false) -> URLRequest {
        let url: URL
        #if CHATTERBOX_RELAY
        let useTLS = secure || encryptedConnection
        #else
        let useTLS = false
        #endif
        if useTLS {
            #if CHATTERBOX_RELAY
            url = DevRoute.url(host, path)
            #else
            preconditionFailure()
            #endif
        } else {
            let address = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
            url = URL(string: "http://\(address):\(Self.port)\(path)")!
        }
        var request = URLRequest(url: url)
        // The chat revision protocol controls freshness; URLSession's HTTP cache must
        // never substitute an earlier transcript for an explicit refresh.
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpMethod = method
        request.httpBody = body
        // Images take longer to send than a message.
        // So do files coming back, such as an original image over a slow connection.
        // The quick check that an address answers at all: a dead one fails in seconds.
        request.timeoutInterval = path == "/v1/addresses" ? 4
            : path.hasPrefix("/v1/browser/start") ? 25
            : path.hasPrefix("/v1/browser/frame") ? 8
            : (body?.count ?? 0) > 5_000_000 ? 180
            : path.hasSuffix("/restart") || path.contains("/files/") ? 60 : (body?.count ?? 0) > 200_000 ? 60 : 6
        if let token { request.setValue(token, forHTTPHeaderField: Companion.tokenHeader) }
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        return request
    }

    /// Throws the Mac's error message when a call didn't succeed.
    private func checkStatus(_ data: Data, _ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse, http.statusCode != 200 else { return }
        let message = (try? Companion.decoder.decode(Companion.ErrorResponse.self, from: data))?.error
        throw MobileError(message: message ?? "Chatterbox answered with error \(http.statusCode).", status: message == nil ? http.statusCode : nil)
    }

    /// Simulator tests reach a test copy of the Mac app on its own port, never the real one.
    private static var port: UInt16 {
        #if DEBUG
        if let test = ProcessInfo.processInfo.environment["CHATTERBOX_TEST_PORT"].flatMap(UInt16.init) { return test }
        #endif
        return Companion.port
    }

    private func moveToFront(_ host: String) {
        #if CHATTERBOX_RELAY
        if relayOnly || internetOnly || (encryptedConnection && !DevRoute.hosts([host]).contains(host)) { return }
        #endif
        guard var connection else { return }
        connection.hosts.removeAll { $0 == host }
        connection.hosts.insert(host, at: 0)
        self.connection = connection
        saveConnection()
    }

    private func saveConnection() {
        #if CHATTERBOX_RELAY
        if encryptedConnection {
            AppPreferences.defaults.set(connection?.hosts.filter { Flavor.localRelayAddress($0) || InternetRelay.host($0) != nil }, forKey: scoped("devKnownAddresses"))
            if hostID == nil { MobileSharedMedia.clearAccess() }
            return
        }
        #endif
        if let data = try? JSONEncoder().encode(connection) { AppPreferences.defaults.set(data, forKey: "connection") }
        syncExtensionAccess()
    }

    /// Mirrors Mac host addresses + token into the App Group container so the Notification Service
    /// Extension can pre-cache reply media and attach rich previews while the app is closed.
    private func syncExtensionAccess() {
        guard hostID == nil else { return }
        #if CHATTERBOX_RELAY
        // The notification extension has no device identity. Never export a
        // TLS-bound token into its HTTP-only shared access file.
        if encryptedConnection { MobileSharedMedia.clearAccess(); return }
        #endif
        // Dev has no notification extension and no App Group. Never export its credentials.
        guard !Flavor.current.isDev, let connection, let token, !connection.hosts.isEmpty else {
            MobileSharedMedia.clearAccess()
            return
        }
        MobileSharedMedia.saveAccess(.init(hosts: connection.hosts, port: Self.port, token: token))
    }

    private func note(_ error: Error) {
        // A refresh cancelled by a newer one (or by leaving the screen) isn't a problem to show.
        if error is CancellationError || (error as? URLError)?.code == .cancelled { return }
        problem = error.localizedDescription
    }
}

/// Finds Chatterbox on the same Wi-Fi with Bonjour, and turns what it finds into an address.
@MainActor
@Observable
final class MacFinder {
    struct Found: Identifiable, Hashable {
        var id: String { name }
        var name: String
        var endpoint: NWEndpoint
    }

    private(set) var found: [Found] = []
    @ObservationIgnored private var browser: NWBrowser?

    func start() {
        guard browser == nil else { return }
        let browser = NWBrowser(for: .bonjour(type: Companion.serviceType, domain: nil), using: .tcp)
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            let found = results.compactMap { result -> Found? in
                guard case .service(let name, _, _, _) = result.endpoint else { return nil }
                return Found(name: name, endpoint: result.endpoint)
            }
            Task { @MainActor in self?.found = found.sorted { $0.name < $1.name } }
        }
        browser.start(queue: .main)
        self.browser = browser
    }

    func stop() {
        browser?.cancel()
        browser = nil
    }

    /// Connects briefly to learn the Mac's IPv4 address.
    func address(of mac: Found) async -> String? {
        let parameters = NWParameters.tcp
        if let ip = parameters.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options { ip.version = .v4 }
        let connection = NWConnection(to: mac.endpoint, using: parameters)
        return await withCheckedContinuation { continuation in
            let once = Once(continuation, connection: connection)
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if case .hostPort(let host, _) = connection.currentPath?.remoteEndpoint {
                        var text = "\(host)"
                        if let percent = text.firstIndex(of: "%") { text = String(text[..<percent]) }
                        once.finish(text)
                    } else {
                        once.finish(nil)
                    }
                case .failed, .cancelled:
                    once.finish(nil)
                default:
                    break
                }
            }
            connection.start(queue: .main)
            DispatchQueue.main.asyncAfter(deadline: .now() + 6) { once.finish(nil) }
        }
    }
}

/// Resumes a lookup once, whichever comes first: an answer, a failure, or the timeout.
private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<String?, Never>?
    private let connection: NWConnection

    init(_ continuation: CheckedContinuation<String?, Never>, connection: NWConnection) {
        self.continuation = continuation
        self.connection = connection
    }

    func finish(_ value: String?) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        guard let pending else { return }
        connection.cancel()
        pending.resume(returning: value)
    }
}

/// The pairing token, kept in the Keychain.
enum Keychain {
    private static let service = Flavor.current.keychainPrefix + ".mobile"

    static func save(_ key: String, _ value: String) {
        delete(key)
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                    kSecAttrAccount as String: key, kSecValueData as String: Data(value.utf8),
                                    kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock]
        SecItemAdd(query as CFDictionary, nil)
    }

    static func read(_ key: String) -> String? {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                    kSecAttrAccount as String: key, kSecReturnData as String: true]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func delete(_ key: String) {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                    kSecAttrAccount as String: key]
        SecItemDelete(query as CFDictionary)
    }
}

/// One open transcript, owned by navigation rather than the detail view's transient
/// SwiftUI tasks. Selecting a row always starts a request, even if the view is retained.
@MainActor
@Observable
final class MobileChatHistory {
    let id: UUID
    private(set) var detail: Companion.ChatDetail?
    private(set) var problem: String?
    private(set) var refreshing = false
    private(set) var loadingEarlier = false
    private(set) var canLoadEarlier = false
    @ObservationIgnored private var visibleTurns = MobileTranscriptCache.turnLimit
    @ObservationIgnored private var fullDetail: Companion.ChatDetail?
    @ObservationIgnored var keepReadingPosition = false
    /// Showing the copy saved on the last visit until the Mac's arrives.
    private(set) var isCached = false
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var generation = UUID()

    private let transcripts: MobileTranscriptCache

    init(id: UUID, cache: MobileTranscriptCache = MobileTranscriptCache()) {
        self.id = id
        transcripts = cache
        if let saved = transcripts.load(id) { detail = saved; isCached = true }
    }

    func cancel() {
        generation = UUID()
        task?.cancel()
        task = nil
        refreshing = false
        loadingEarlier = false
    }

    /// Only an explicit request expands the open view. Cache writes always
    /// trim independently, including prefetches and mutation responses.
    private func display(_ fresh: Companion.ChatDetail, preserveReading: Bool = false) {
        fullDetail = fresh
        // A new turn must not evict the one currently being read. Only retain
        // these additional turns for this visit. Disk cache stays at two.
        if (keepReadingPosition || preserveReading),
           let oldest = detail?.items.first(where: { $0.kind == .user && !$0.isQueued }),
           let index = fresh.items.firstIndex(where: { $0.id == oldest.id }) {
            let count = fresh.items[index...].lazy.filter { $0.kind == .user && !$0.isQueued }.count
            visibleTurns = max(visibleTurns, count)
        }
        let shown = fresh.keepingRecentTurns(visibleTurns)
        detail = shown
        canLoadEarlier = shown.items.count < fresh.items.count
        transcripts.save(shown)
    }

    /// Loads one previous turn into the open transcript. Uses the already-fetched full
    /// transcript immediately when available so scrolling up feels instant with no flicker.
    @discardableResult
    func loadEarlier(in store: MobileStore) async -> Bool {
        guard canLoadEarlier, !loadingEarlier else { return false }
        if let fullDetail {
            visibleTurns += 1
            let shown = fullDetail.keepingRecentTurns(visibleTurns)
            let added = shown.items.count > (detail?.items.count ?? 0)
            detail = shown
            canLoadEarlier = shown.items.count < fullDetail.items.count
            return added
        }
        let before = detail?.items.count ?? 0
        await refresh(in: store, force: true, expand: true).value
        return (detail?.items.count ?? 0) > before
    }

    /// A mutation's returned transcript supersedes any older GET still in flight.
    func apply(_ fresh: Companion.ChatDetail, preserveReading: Bool = false) {
        cancel()
        display(fresh, preserveReading: preserveReading)
        isCached = false
        problem = nil
    }

    @discardableResult
    func refresh(in store: MobileStore, force: Bool = false, expand: Bool = false) -> Task<Void, Never> {
        if let task, !force || loadingEarlier { return task }
        cancel()
        loadingEarlier = expand
        let token = UUID()
        generation = token
        refreshing = true
        let request = Task { @MainActor in
            defer {
                if generation == token { task = nil; refreshing = false; loadingEarlier = false }
            }
            do {
                // A saved copy's revision may predate a restart on the Mac: ask for the whole thing.
                let response = try await store.detail(id, since: force || isCached ? nil : detail?.revision)
                guard !Task.isCancelled, generation == token else { return }
                if case .detail(let fresh) = response {
                    let wasRunning = detail?.summary.isRunning == true
                    if expand { visibleTurns += 1 }
                    display(fresh)
                    store.applySummary(fresh.summary)
                    // When an open turn finishes, pull the full list immediately so Activity,
                    // New Replies, and the widget get the new TurnCompletion right away.
                    if wasRunning && !fresh.summary.isRunning {
                        Task { await store.loadChats(force: true) }
                    }
                }
                isCached = false
                problem = nil
            } catch {
                guard !Task.isCancelled, generation == token else { return }
                problem = error.localizedDescription
            }
        }
        task = request
        return request
    }
}

/// Reports a download's bytes as they arrive (an image's progress bar): received, and the
/// total the Mac said to expect (0 when it didn't say).
private final class DownloadProgress: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let report: @MainActor @Sendable (Int64, Int64) -> Void
    private var watching: NSKeyValueObservation?
    init(report: @escaping @MainActor @Sendable (Int64, Int64) -> Void) { self.report = report }

    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        let report = report
        watching = task.observe(\.countOfBytesReceived, options: [.initial, .new]) { task, _ in
            let received = task.countOfBytesReceived, expected = max(task.countOfBytesExpectedToReceive, 0)
            Task { @MainActor in report(received, expected) }
        }
    }
}
