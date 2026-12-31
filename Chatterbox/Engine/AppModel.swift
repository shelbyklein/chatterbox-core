import AppKit
import Foundation
import Observation

/// Owns the list of conversations and saves each one as JSON in Application Support.
@MainActor
@Observable
final class AppModel {
    private(set) var sessions: [ChatSession] = [] {
        didSet { sessionsChanged() }
    }
    /// Startup progress remains visible until the first complete list is available.
    private(set) var sessionLoadStatus: String?
    private var loadedSessionList = false
    /// Groups of chats sharing a folder (see Studios.swift).
    var studios: [Studio] = []
    /// Top-level ICM Hubs (Vertical brand Hubs + Tag-Backed Hubs; see Hub.swift).
    var hubs: [Hub] = []
    /// Superficial sidebar categories and optional manual ordering for standalone Chats (see ChatCategory.swift).
    var chatCategories = ChatCategoryConfig()
    /// The Studio whose instructions are open for editing.
    var editingStudioInstructions: UUID?
    /// A Studio whose Tools sheet is open.
    var editingStudioTools: UUID?
    var selectedID: UUID? {
        didSet {
            if selectedID != nil { selectionClearedByArchive = false }
            showingArchive = false
            showingAgentBrowser = false; showingDoodles = false
            issueBoardFolder = nil
            showingHome = false
            showingAutomations = false
            showingCommandCenter = false
            if let session = sessions.first(where: { $0.id == selectedID }) {
                // Each view keeps the session it was last in (see showView).
                rememberSession(session)
                // Staying in the Activity or Hubs sidebar keeps that sidebar on the left while
                // opening the clicked session in the wide right pane.
                if showingActivity || showingHubs {
                    studioSidebarID = nil
                    showingChatsSidebar = false
                    showingAgentsSidebar = false
                } else if session.record.agentID != nil {
                    studioSidebarID = nil
                    showingChatsSidebar = false
                    showingAgentsSidebar = true
                } else {
                    showingAgentsSidebar = false
                    // A chat whose Studio is gone is listed under Chats (see sidebarChats).
                    // Opening a Studio's linked project from inside that Studio keeps the Studio sidebar open.
                    if let studioID = session.record.studioID, activeStudios.contains(where: { $0.id == studioID }) {
                        studioSidebarID = studioID
                    } else if let current = studioSidebarID,
                              let folder = session.record.projectFolder,
                              ProjectStudioLinks.shared.studioID(for: folder) == current,
                              activeStudios.contains(where: { $0.id == current }) {
                        studioSidebarID = current
                    } else {
                        studioSidebarID = nil
                    }
                    showingChatsSidebar = studioSidebarID == nil && Self.view(of: session) != .projects
                    if studioSidebarID != nil { AppPreferences.defaults.set(false, forKey: "sidebarStudiosCollapsed") }
                }
            }
            if RuntimeClient.usesDaemon, selectedID != oldValue, let oldValue { releaseUnseenTranscript(oldValue) }
            guard selectedID != oldValue, let session = sessions.first(where: { $0.id == selectedID }) else { return }
            Diagnostics.note("Opened \u{201C}\(session.title)\u{201D} (\(session.items.count) rows\(session.isRunning ? ", working" : ""))")
            if RuntimeClient.usesDaemon {
                if !restoringNavigation { AppPreferences.defaults.set(session.id.uuidString, forKey: "macLastOpenSession") }
                if RuntimeClient.shared.connected { refreshSession(session.id, immediately: true) }
            }
        }
    }
    /// List refreshes must not reopen a chat after the user archived the selected one.
    @ObservationIgnored private var selectionClearedByArchive = false
    /// The main views, each returning to where it was left.
    enum MainView: String { case projects, studios, chats, agents }

    /// The view a session belongs to: Agents (its own top-level category), its Studio's,
    /// its project's (worktrees and Sidechats too), or Chats.
    static func view(of session: ChatSession) -> MainView {
        if session.record.agentID != nil { return .agents }
        if session.record.studioID != nil { return .studios }
        if session.record.projectFolder != nil || session.record.worktreeOf != nil || session.record.sidechatProjectFolder != nil { return .projects }
        return .chats
    }

    /// Each view's last session (or "overview" for the Studios page), by view.
    @ObservationIgnored private var lastInView: [String: String] = AppPreferences.defaults.dictionary(forKey: "lastSessionInView") as? [String: String] ?? [:]

    private func rememberSession(_ session: ChatSession) {
        lastInView[Self.view(of: session).rawValue] = session.id.uuidString
        AppPreferences.defaults.set(lastInView, forKey: "lastSessionInView")
    }

    /// The Studios overview page, rather than a Studio session, was the last place in Studios.
    func rememberStudiosOverview() {
        lastInView[MainView.studios.rawValue] = "overview"
        AppPreferences.defaults.set(lastInView, forKey: "lastSessionInView")
    }

    /// Section buttons always open the session columns, including when a remembered
    /// session was archived or moved. They never leave another section's chat selected.
    func showView(_ view: MainView) {
        showingArchive = false
        showingAgentBrowser = false; showingDoodles = false
        issueBoardFolder = nil
        showingSettings = false; showingActivity = false; showingCommandCenter = false; showingAutomations = false; showingHubs = false
        let independent = view == .chats ? Set(independentChats.map(\.id)) : []
        let candidates = activeSessions.filter { session in
            Self.view(of: session) == view &&
            (view != .chats || independent.contains(session.id)) &&
            (view != .studios || activeStudios.contains(where: { $0.id == session.record.studioID })) &&
            (view != .agents || session.record.automationID == nil)
        }
        let last = lastInView[view.rawValue].flatMap(UUID.init(uuidString:))
            .flatMap { id in candidates.first { $0.id == id } }
        let recent = candidates.sorted { $0.lastActivity > $1.lastActivity }
        let destination = last ?? recent.first(where: { Attention.shared.needsAttention($0) }) ?? recent.first
        emptySidebarView = view
        selectedID = destination?.id
        showingHome = false
        studioSidebarID = view == .studios ? destination?.record.studioID : nil
        showingChatsSidebar = view == .chats
        showingAgentsSidebar = view == .agents
        sidebarRevealRequest += 1
    }

    /// Shows the Activity card sidebar on the left while keeping the open session on the right.
    func showActivity() {
        showingArchive = false
        showingAgentBrowser = false; showingDoodles = false
        issueBoardFolder = nil
        showingSettings = false
        showingHome = false
        showingHubs = false
        showingCommandCenter = false
        showingAutomations = false
        studioSidebarID = nil
        showingChatsSidebar = false
        showingAgentsSidebar = false
        showingActivity = true
        sidebarRevealRequest += 1
    }

    var showingCloneFromGitHub = false
    var showingNewProject = false
    /// Projects, standalone chats, and Agents have separate sidebar pages in the Mac UI.
    var showingChatsSidebar = false
    var showingAgentsSidebar = false
    private var emptySidebarView: MainView = .projects
    var showingStudiosSidebar: Bool { studioSidebarID != nil || (selectedID == nil && emptySidebarView == .studios) }
    var studioSidebarID: UUID?
    var sidebarStudio: Studio? { studio(studioSidebarID) }
    /// Settings, shown in the main window in place of the chat.
    var showingHome = false { didSet { if showingHome { showingHubs = false; showingArchive = false; showingAgentBrowser = false; showingDoodles = false; showingActivity = false; showingCommandCenter = false; showingAutomations = false; issueBoardFolder = nil } } }
    var showingHubs = false { didSet { if showingHubs { showingHome = false; showingArchive = false; showingAgentBrowser = false; showingDoodles = false; showingActivity = false; showingSettings = false; showingCommandCenter = false; showingAutomations = false; issueBoardFolder = nil } } }
    var selectedHubID: UUID?
    /// The destination sidebar can mount after the move sheet closes.
    struct SpaceMove: Equatable {
        let hubID: UUID
        let spaceID: String
        let threadID: UUID
    }
    var pendingSpaceMove: SpaceMove?
    /// Questions about a Space's main thread (SpaceMainDialogs), and why one couldn't be done.
    var startingFresh: ChatSession?
    var archivingMain: ChatSession?
    var spaceProblem: String?
    /// The new thread of a Start Fresh, to open once it's in the list (followHandOver).
    @ObservationIgnored var followWhenListed: UUID?
    var showingActivity = false { didSet { if showingActivity { showingHubs = false; showingArchive = false; showingAgentBrowser = false; showingDoodles = false; showingHome = false; showingSettings = false; showingCommandCenter = false; showingAutomations = false; issueBoardFolder = nil; studioSidebarID = nil; showingChatsSidebar = false; showingAgentsSidebar = false } } }
    var showingCommandCenter = false { didSet { if showingCommandCenter { showingHubs = false; showingArchive = false; showingAgentBrowser = false; showingDoodles = false; showingHome = false; showingActivity = false; showingSettings = false; showingAutomations = false; issueBoardFolder = nil } } }
    var showingAutomations = false { didSet { if showingAutomations { showingHubs = false; showingArchive = false; showingAgentBrowser = false; showingDoodles = false; showingHome = false; showingActivity = false; showingCommandCenter = false; showingSettings = false; issueBoardFolder = nil } } }
    /// Embedded interactive viewer for persistent headless `agent-browser` (CDP) in the center pane.
    var showingAgentBrowser = false {
        didSet {
            if showingAgentBrowser {
                showingHubs = false; showingArchive = false; issueBoardFolder = nil; showingHome = false; showingActivity = false
                showingSettings = false; showingCommandCenter = false; showingAutomations = false; webPage = nil
                showingDoodles = false
            }
        }
    }
    /// The pages agents made, in the center pane (DoodlesView.swift). The sidebar stays as it was,
    /// Hubs and Activity included, and so does the chat, or its pinned page, underneath.
    var showingDoodles = false {
        didSet {
            if showingDoodles {
                showingArchive = false; showingAgentBrowser = false; showingHome = false; showingSettings = false
                showingCommandCenter = false; showingAutomations = false; issueBoardFolder = nil
            }
        }
    }
    /// A project's issue board in the center pane (IssueBoardView, plans/project-issues.md): the
    /// project's folder; nil when it's closed.
    var issueBoardFolder: String? {
        didSet {
            if issueBoardFolder != nil {
                showingHubs = false; showingArchive = false; showingAgentBrowser = false; showingDoodles = false; showingHome = false; showingActivity = false; showingSettings = false
                showingCommandCenter = false; showingAutomations = false; webPage = nil
            }
        }
    }
    /// Archived threads are browsed in the center pane, independently of sidebar filters.
    var showingArchive = false {
        didSet {
            if showingArchive {
                showingHubs = false; showingAgentBrowser = false; showingDoodles = false
                issueBoardFolder = nil
                showingHome = false; showingActivity = false; showingSettings = false
                showingCommandCenter = false; showingAutomations = false; webPage = nil
            }
        }
    }
    /// Feedback (toolbar): the window's screenshot being annotated, then what goes into the
    /// Chatterbox session's message box.
    var feedbackShot: Attachment?
    var composerInsertion: ComposerInsertion?
    var showingSettings = false { didSet { if showingSettings { showingHubs = false; showingArchive = false; showingAgentBrowser = false; showingDoodles = false; showingHome = false; showingActivity = false; showingCommandCenter = false; showingAutomations = false } } }

    func showHubs(selecting id: UUID? = nil) {
        if let id { selectedHubID = id }
        else if selectedHubID == nil { selectedHubID = activeHubs.first?.id }
        showingHubs = true
        studioSidebarID = nil
        showingChatsSidebar = false
        showingAgentsSidebar = false
        sidebarRevealRequest += 1
    }
    @ObservationIgnored weak var mainChatWindow: NSWindow?
    @ObservationIgnored var revealMainChatWindow: (() -> Void)?
    /// Sidebar toolbar/keyboard requests, consumed by the single column container.
    var sidebarToggleRequest = 0
    /// Bumped by the toolbar's About this Thread (⌥⌘0): the chat in front shows or hides its thread sidebar.
    var threadSidebarToggleRequest = 0
    /// Section navigation reveals the sidebar in narrow windows, without toggling it shut.
    var sidebarRevealRequest = 0
    /// The Add Pin sheet, when open.
    var pinSheet: PinSheetRequest?
    /// Websites open inside Chatterbox, each in its own project's (or Studio's, or chat's)
    /// place: switching to another project shows its page, or its chat, instead.
    var webPages: [String: WebPage] = [:]

    /// Whose page the open chat shows: its project or Studio, or else the chat itself.
    private var pageKey: String? {
        guard let session = selected else { return nil }
        return pinPlace(for: session)?.key ?? "chat:" + session.id.uuidString
    }

    /// The page open for the selected chat's project, if any.
    var webPage: WebPage? {
        get { pageKey.flatMap { webPages[$0] } }
        set { if let key = pageKey { webPages[key] = newValue } }
    }

    /// Shows a page in place of the chat; another page replaces the one that's open.
    func openPage(_ url: URL) {
        showingArchive = false
        showingAgentBrowser = false; showingDoodles = false
        webPage = WebPage(url: url)
    }

    var activeSessions: [ChatSession] { sessionIndex.active }

    // MARK: Session index

    /// Who's whose, looked up once per change rather than scanned per row. The sidebar and the
    /// Home list ask for a thread's Sidechats and worktrees for every thread they draw, and with
    /// hundreds of sessions those scans held the main thread (40% CPU and hang reports while
    /// the Mac was busy). Rebuilt when the session list changes or a session's place does:
    /// ChatSession reports the latter through `placeChanged` (see ConversationRecord.Place).
    struct SessionIndex {
        var allByID: [UUID: ChatSession] = [:]
        var active: [ChatSession] = []
        var activeByID: [UUID: ChatSession] = [:]
        var agentSessions = Set<UUID>()
        /// Sidechats (and work threads) by the parent they're under.
        var sidechatsOf: [UUID: [ChatSession]] = [:]
        /// Sidequests by the chat that sent them.
        var sidequestsOf: [UUID: [ChatSession]] = [:]
        /// Worktree chats by their project's folder (normalized).
        var worktreesOf: [String: [ChatSession]] = [:]
        /// Top-level active project sessions by normalized folder, for resolving worktree parents.
        var projectByFolder: [String: ChatSession] = [:]
        /// Active non-agent project sessions (`projectFolder != nil && worktreeOf == nil`).
        var sidebarProjects: [ChatSession] = []
        /// Active non-agent, non-project sessions (candidate pool for standalone sidebar chats).
        var nonProjectChats: [ChatSession] = []
        /// Active non-agent project sessions (`projectFolder != nil && worktreeOf == nil`) by normalized folder.
        var sidebarProjectByFolder: [String: ChatSession] = [:]
        /// Active non-agent sessions directly owned by a Hub (`record.hubID`).
        var sessionsByHubID: [UUID: [ChatSession]] = [:]
        /// Active non-agent sessions directly owned by a Studio (`record.studioID`).
        var sessionsByStudioID: [UUID: [ChatSession]] = [:]
        /// Active non-studio, non-agent sessions indexed by their normalized folder and every
        /// ancestor path so Hub Space lookups are O(1) instead of scanning all active sessions.
        var nonStudioSessionsUnderFolder: [String: [ChatSession]] = [:]
        /// Archived sessions, newest first.
        var archived: [ChatSession] = []
        /// Every tag in use, each once (as first written), in alphabetical order.
        var tags: [String] = []
        /// Chatterbox itself (the single docked project), cached once per structure change.
        var chatterboxProject: ChatSession? = nil
        /// IDs of Chatterbox plus all its active sidechats, work threads, sidequests, and worktrees.
        var chatterboxFamilyIDs: Set<UUID> = []
    }
    private static func ancestorPaths(of normalizedPath: String) -> [String] {
        guard !normalizedPath.isEmpty, normalizedPath != "/" else { return [] }
        var paths: [String] = [normalizedPath]
        var current = normalizedPath
        while let slash = current.lastIndex(of: "/"), slash > current.startIndex {
            current = String(current[..<slash])
            paths.append(current)
        }
        return paths
    }
    @ObservationIgnored private var cachedIndex: (revision: Int, index: SessionIndex)?
    /// Goes up on every change to the sessions' structure; whoever reads the index observes it.
    private(set) var sessionIndexRevision = 0
    private var sessionIndex: SessionIndex {
        if let cachedIndex, cachedIndex.revision == sessionIndexRevision { return cachedIndex.index }
        var index = SessionIndex()
        // The archive and the tag list were recomputed for every sidebar row on every redraw
        // (15% and 5% of the main thread during a reply, with 647 sessions): once per change here.
        var archived: [(Date, ChatSession)] = [], tagsSeen: [String: String] = [:]
        for session in sessions {
            index.allByID[session.id] = session
            let record = session.record
            if record.agentID != nil { index.agentSessions.insert(session.id) }
            if let date = record.archivedAt { archived.append((date, session)) }
            for tag in record.tags ?? [] where tagsSeen[tag.lowercased()] == nil { tagsSeen[tag.lowercased()] = tag }
        }
        index.archived = archived.sorted { $0.0 > $1.0 }.map(\.1)
        index.tags = tagsSeen.values.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        for session in sessions where session.record.archivedAt == nil {
            index.active.append(session)
            index.activeByID[session.id] = session
            let record = session.record
            if let parent = record.sidechatOf, !(record.workOf == parent && index.agentSessions.contains(parent)) {
                index.sidechatsOf[parent, default: []].append(session)
            }
            if let parent = record.sidequestOf { index.sidequestsOf[parent, default: []].append(session) }
            if record.agentID == nil {
                if let hubID = record.hubID { index.sessionsByHubID[hubID, default: []].append(session) }
                if let studioID = record.studioID { index.sessionsByStudioID[studioID, default: []].append(session) }
                if let folder = record.projectFolder, record.worktreeOf == nil {
                    index.sidebarProjects.append(session)
                    let normalized = Self.normalize(folder)
                    if index.sidebarProjectByFolder[normalized] == nil { index.sidebarProjectByFolder[normalized] = session }
                } else if record.projectFolder == nil {
                    index.nonProjectChats.append(session)
                }
                if record.studioID == nil {
                    let primary = (record.worktreeOf ?? record.projectFolder ?? record.threadFolder).map(Self.normalize)
                    if let primary {
                        for ancestor in Self.ancestorPaths(of: primary) {
                            index.nonStudioSessionsUnderFolder[ancestor, default: []].append(session)
                        }
                    }
                    if let pf = record.projectFolder.map(Self.normalize), pf != primary {
                        for ancestor in Self.ancestorPaths(of: pf) {
                            index.nonStudioSessionsUnderFolder[ancestor, default: []].append(session)
                        }
                    }
                }
            }
            if let folder = record.worktreeOf { index.worktreesOf[Self.normalize(folder), default: []].append(session) }
            else if record.sidechatOf == nil {
                if let folder = record.projectFolder {
                    let normalized = Self.normalize(folder)
                    if index.projectByFolder[normalized] == nil { index.projectByFolder[normalized] = session }
                }
                if let folder = record.convertedProjectFolder {
                    let normalized = Self.normalize(folder)
                    if index.projectByFolder[normalized] == nil { index.projectByFolder[normalized] = session }
                }
            }
        }
        // Precompute the docked Chatterbox project and its full family ID set in O(1) lookup time
        // so ActivitySidebar / SidebarActivityStrip never scan all sessions per frame.
        if let root = index.sidebarProjectByFolder.values.first(where: { $0.record.isMainChatterboxThread }) {
            index.chatterboxProject = root
            var ids = Set<UUID>([root.id])
            func collectChildren(of parentID: UUID) {
                for child in index.sidechatsOf[parentID] ?? [] where ids.insert(child.id).inserted {
                    collectChildren(of: child.id)
                }
                for child in index.sidequestsOf[parentID] ?? [] where ids.insert(child.id).inserted {
                    collectChildren(of: child.id)
                }
            }
            collectChildren(of: root.id)
            if let folder = root.record.projectFolder {
                for branch in index.worktreesOf[Self.normalize(folder)] ?? [] where ids.insert(branch.id).inserted {
                    collectChildren(of: branch.id)
                }
            }
            index.chatterboxFamilyIDs = ids
        }
        cachedIndex = (sessionIndexRevision, index)
        sessionIndexRebuilds += 1
        return index
    }
    private func sessionsChanged() {
        sessionIndexRevision += 1
        // A chat added or removed: the next launch's list should have it soon.
        if loadedSessionList, !restoringNavigation { saveNavigationSoon(after: .seconds(2)) }
        for session in sessions where session.placeChanged == nil {
            session.placeChanged = { [weak self] in self?.sessionIndexRevision += 1 }
        }
    }
    /// How many times the index was rebuilt (tests check that drawing doesn't rebuild it).
    @ObservationIgnored private(set) var sessionIndexRebuilds = 0

    /// Threads pinned to the top of the sidebar, in pin order; kept in this Mac's preferences.
    var pinnedThreadIDs: [UUID] = (AppPreferences.defaults.stringArray(forKey: "macPinnedThreads") ?? []).compactMap(UUID.init) {
        didSet { AppPreferences.defaults.set(pinnedThreadIDs.map(\.uuidString), forKey: "macPinnedThreads") }
    }
    /// The pinned threads still open (archived ones drop out until they're unarchived).
    var pinnedThreads: [ChatSession] {
        let index = sessionIndex
        return pinnedThreadIDs.compactMap { index.activeByID[$0] }
    }
    func isPinnedThread(_ session: ChatSession) -> Bool { pinnedThreadIDs.contains(session.id) }
    /// Top-level threads only: a worktree or Sidechat stays under its parent.
    func canPinThread(_ session: ChatSession) -> Bool {
        session.record.worktreeOf == nil && session.record.sidechatOf == nil
    }
    /// The pins the service has (the phone may have changed them while the app was closed).
    func reloadPinnedThreads() {
        let saved = (AppPreferences.defaults.stringArray(forKey: "macPinnedThreads") ?? []).compactMap(UUID.init)
        if saved != pinnedThreadIDs { pinnedThreadIDs = saved }
    }

    /// Goes up when the automations change from the phone ("automations.changed" from the
    /// service): the Automations screens reload, rather than save over the change.
    var automationsRevision = 0
    /// Automations changed or ran from the phone (CompanionServer), where the app runs it itself.
    func automationsChanged() { automationsRevision += 1 }
    func markChatSeen(_ id: UUID) { Attention.shared.markSeen(id, syncToRuntime: false) }
    var seenByChat: [String: Date] { [:] }

    // MARK: - Delayed send

    /// A prompt waiting out the user's send-delay countdown, rendered with the user's chosen animation style.
    struct DelayedPrompt: Identifiable, Equatable {
        let id = UUID()
        var text: String
        var attachments: [Attachment]
        var startedAt: Date
        var fireAt: Date
    }

    var delayedPrompts: [UUID: DelayedPrompt] = [:]
    @ObservationIgnored private var delayedPromptTasks: [UUID: Task<Void, Never>] = [:]

    /// Stages (or combines into) a delayed prompt for `session` and resets its countdown.
    func stageDelayedPrompt(for session: ChatSession, text: String, attachments: [Attachment], seconds: Int) {
        let id = session.id
        let now = Date()
        let fireAt = now.addingTimeInterval(Double(seconds))
        if var existing = delayedPrompts[id] {
            existing.text = SendDelayPreference.combine(existing.text, with: text)
            existing.attachments.append(contentsOf: attachments)
            existing.startedAt = now
            existing.fireAt = fireAt
            delayedPrompts[id] = existing
        } else {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            delayedPrompts[id] = DelayedPrompt(text: trimmed, attachments: attachments, startedAt: now, fireAt: fireAt)
        }
        delayedPromptTasks[id]?.cancel()
        delayedPromptTasks[id] = Task { @MainActor [weak self, weak session] in
            let wait = max(0.05, fireAt.timeIntervalSinceNow)
            try? await Task.sleep(for: .milliseconds(Int((wait * 1000).rounded())))
            guard !Task.isCancelled, let self, let session,
                  let prompt = self.delayedPrompts[id], prompt.fireAt == fireAt else { return }
            self.delayedPrompts[id] = nil
            self.delayedPromptTasks[id] = nil
            session.send(prompt.text, attachments: prompt.attachments)
        }
    }

    /// Dispatches any pending delayed prompt immediately, optionally combining extra text/files.
    func flushDelayedPrompt(for session: ChatSession, appendingText text: String = "", attachments: [Attachment] = [], now: Bool = false) {
        let id = session.id
        delayedPromptTasks.removeValue(forKey: id)?.cancel()
        let pending = delayedPrompts.removeValue(forKey: id)
        let combinedText = SendDelayPreference.combine(pending?.text ?? "", with: text)
        let combinedFiles = (pending?.attachments ?? []) + attachments
        guard !combinedText.isEmpty || !combinedFiles.isEmpty else { return }
        if now { session.sendNow(combinedText, attachments: combinedFiles) }
        else { session.send(combinedText, attachments: combinedFiles) }
    }

    /// Cancels the countdown and returns the pending prompt so the composer can edit it again.
    func recallDelayedPrompt(for chatID: UUID) -> DelayedPrompt? {
        delayedPromptTasks.removeValue(forKey: chatID)?.cancel()
        return delayedPrompts.removeValue(forKey: chatID)
    }

    /// Pin or unpin from the phone (CompanionServer), where the app runs it itself.
    func setPinned(_ session: ChatSession, _ pinned: Bool) {
        if pinned != isPinnedThread(session) { togglePinnedThread(session) }
    }

    func togglePinnedThread(_ session: ChatSession) {
        if isPinnedThread(session) { pinnedThreadIDs.removeAll { $0 == session.id } }
        else if canPinThread(session) { pinnedThreadIDs.append(session.id) }
    }

    /// Projects (by recent activity, staleness, or name), then each open Studio's chats, then other chats by most recent: the
    /// sidebar's order, which Next and Previous Chat follow.
    var sidebarProjects: [ChatSession] {
        ordered(sessionIndex.sidebarProjects, by: ProjectSort.current, name: \.projectName)
    }

    /// Chatterbox itself — the single docked project at the bottom of the Mac sidebar (O(1) via SessionIndex).
    var chatterboxProject: ChatSession? { sessionIndex.chatterboxProject }

    /// IDs of Chatterbox plus all its active sidechats, work threads, sidequests, and worktrees (O(1) via SessionIndex).
    var chatterboxFamilyIDs: Set<UUID> { sessionIndex.chatterboxFamilyIDs }

    /// Opens a session (such as Chatterbox or one of its sidechats/work threads from the bottom dock)
    /// in the right pane without switching away from the current sidebar tab.
    func openInCurrentSidebar(_ session: ChatSession) {
        let keepChats = showingChatsSidebar
        let keepAgents = showingAgentsSidebar
        let keepActivity = showingActivity
        let keepHubs = showingHubs
        let keepStudio = studioSidebarID
        selectedID = session.id
        if keepChats {
            showingChatsSidebar = true
            showingAgentsSidebar = false
        } else if keepAgents {
            showingAgentsSidebar = true
            showingChatsSidebar = false
        } else if keepActivity {
            showingActivity = true
        } else if keepHubs {
            showingHubs = true
        } else if let keepStudio {
            studioSidebarID = keepStudio
            showingChatsSidebar = false
        }
    }
    /// Threads in a sort's order; ties go by name.
    func ordered(_ threads: [ChatSession], by sort: ProjectSort, name: @escaping (ChatSession) -> String) -> [ChatSession] {
        let byName: (ChatSession, ChatSession) -> Bool = { name($0).localizedStandardCompare(name($1)) == .orderedAscending }
        switch sort {
        case .name: return threads.sorted(by: byName)
        case .recent: return threads.sorted { $0.lastActivity != $1.lastActivity ? $0.lastActivity > $1.lastActivity : byName($0, $1) }
        case .stalest: return threads.sorted { $0.lastActivity != $1.lastActivity ? $0.lastActivity < $1.lastActivity : byName($0, $1) }
        case .active: return mostActive(threads)
        }
    }
    /// Projects by how busy they are, counting their worktrees' and Sidechats' turns.
    private func mostActive(_ projects: [ChatSession]) -> [ChatSession] {
        var ranks: [UUID: (day: Int, week: Int, perDay: Double)] = [:]
        for project in projects {
            var total: (day: Int, week: Int, perDay: Double) = (0, 0, 0)
            for chat in [project] + worktrees(of: project) + sidechats(of: project) {
                let rank = chat.activityRank
                total.day += rank.day; total.week += rank.week; total.perDay += rank.perDay
            }
            ranks[project.id] = total
        }
        return projects.sorted { a, b in
            let x = ranks[a.id] ?? (0, 0, 0), y = ranks[b.id] ?? (0, 0, 0)
            if x.day != y.day { return x.day > y.day }
            if x.week != y.week { return x.week > y.week }
            if x.perDay != y.perDay { return x.perDay > y.perDay }
            return a.lastActivity > b.lastActivity
        }
    }

    /// Chats in neither a project nor a Studio. A chat whose Studio is gone shows here too.
    /// Agent sessions have their own top-level Agents category.
    var sidebarChats: [ChatSession] {
        let studioIDs = Set(activeStudios.map(\.id))
        let hubIDs = Set(activeHubs.map(\.id))
        let chats = sessionIndex.nonProjectChats.filter { session in
            !hasVisibleSidechatParent(session)
                && !(session.record.studioID.map(studioIDs.contains) ?? false)
                && !(session.record.hubID.map(hubIDs.contains) ?? false)
        }
        return ordered(chats, by: ProjectSort.currentForChats, name: \.title)
    }

    /// What the Chats sidebar lists: `sidebarChats`, less the sidequests filed there whose
    /// thread is in a Hub, project or Agent. A nested thread goes where its parent is.
    var independentChats: [ChatSession] {
        let chats = sidebarChats
        let ids = Set(chats.map(\.id))
        return chats.filter { chat in nestingRoot(of: chat).map { ids.contains($0.id) } ?? true }
    }

    /// Opens the sidebar `session` is listed in, for the places that jump straight to a thread
    /// (the menu bar, an alert).
    func showSidebar(listing session: ChatSession) {
        let root = nestingRoot(of: session) ?? session
        if root.record.agentID == nil, let hub = root.record.hubID, activeHubs.contains(where: { $0.id == hub }) {
            showHubs(selecting: hub)
            return
        }
        showingAgentsSidebar = session.record.agentID != nil
        showingChatsSidebar = session.record.agentID == nil && session.record.projectFolder == nil && session.record.studioID == nil
    }

    var orderedChatCategories: [ChatCategory] { chatCategories.orderedCategories }
    func chatCategory(_ id: UUID?) -> ChatCategory? { chatCategories.category(id) }

    /// Orders a group of Chats by manual drag order (if set) with any newly created/unlisted chats
    /// floating ahead in the active sidebar sort order.
    func orderedChats(_ chats: [ChatSession], in categoryID: UUID?) -> [ChatSession] {
        let manual = chatCategories.chatOrder(for: categoryID)
        guard !manual.isEmpty else { return chats }
        var rank: [UUID: Int] = [:]
        for (idx, id) in manual.enumerated() { rank[id] = idx }
        let unlisted = chats.filter { rank[$0.id] == nil }
        let listed = chats.filter { rank[$0.id] != nil }.sorted { (rank[$0.id] ?? 0) < (rank[$1.id] ?? 0) }
        return unlisted + listed
    }

    @discardableResult
    func createChatCategory(name: String, colorHex: String? = nil) -> ChatCategory? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let nextOrder = (chatCategories.categories.map(\.sortOrder).max() ?? -1) + 1
        let color = colorHex ?? ChatCategory.defaultPalette[chatCategories.categories.count % ChatCategory.defaultPalette.count]
        let category = ChatCategory(name: trimmed, colorHex: color, sortOrder: nextOrder)
        chatCategories.categories.append(category)
        saveChatCategories()
        return category
    }

    func renameChatCategory(_ id: UUID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let idx = chatCategories.categories.firstIndex(where: { $0.id == id }) else { return }
        chatCategories.categories[idx].name = trimmed
        saveChatCategories()
    }

    func recolorChatCategory(_ id: UUID, to colorHex: String?) {
        guard let idx = chatCategories.categories.firstIndex(where: { $0.id == id }) else { return }
        chatCategories.categories[idx].colorHex = colorHex
        saveChatCategories()
    }

    func deleteChatCategory(_ id: UUID) {
        guard chatCategories.categories.contains(where: { $0.id == id }) else { return }
        for session in sessions where session.record.chatCategoryID == id {
            session.setChatCategory(nil)
        }
        chatCategories.categories.removeAll { $0.id == id }
        let ordered = chatCategories.orderedCategories
        chatCategories.categories = ordered.enumerated().map { idx, cat in
            var copy = cat; copy.sortOrder = idx; return copy
        }
        saveChatCategories()
    }

    @discardableResult
    func moveChatCategory(from sourceID: UUID, to targetID: UUID) -> Bool {
        guard chatCategories.moveCategory(from: sourceID, to: targetID) else { return false }
        saveChatCategories()
        return true
    }

    func setChatCategory(_ session: ChatSession, to categoryID: UUID?) {
        guard session.isStandaloneChat else { return }
        let validID = categoryID.flatMap { id in chatCategories.categories.contains(where: { $0.id == id }) ? id : nil }
        if session.record.chatCategoryID != validID {
            session.setChatCategory(validID)
            chatCategories.removeChatFromAllOrders(session.id)
            saveChatCategories()
        }
    }

    /// Moves `chatID` into `categoryID` (nil = Uncategorized) and places it before `targetChatID` (or at the end).
    func reorderChat(_ chatID: UUID, in categoryID: UUID?, before targetChatID: UUID?, currentGroupIDs: [UUID]) {
        guard let session = sessions.first(where: { $0.id == chatID }), session.isStandaloneChat else { return }
        let validID = categoryID.flatMap { id in chatCategories.categories.contains(where: { $0.id == id }) ? id : nil }
        if session.record.chatCategoryID != validID {
            session.setChatCategory(validID)
        }
        chatCategories.reorderChat(chatID, in: validID, before: targetChatID, currentGroupIDs: currentGroupIDs)
        saveChatCategories()
    }

    func resetChatOrder(in categoryID: UUID?) {
        guard !chatCategories.chatOrder(for: categoryID).isEmpty else { return }
        chatCategories.setChatOrder([], for: categoryID)
        saveChatCategories()
    }

    var activeHubs: [Hub] { Hub.ordered(hubs.filter { $0.archivedAt == nil }) }
    func hub(_ id: UUID?) -> Hub? { id.flatMap { id in hubs.first { $0.id == id } } }

    func chats(in hub: Hub) -> [ChatSession] {
        let items = (sessionIndex.sessionsByHubID[hub.id] ?? []).filter { !hasVisibleSidechatParent($0) }
        return ordered(items, by: ProjectSort.currentForStudios, name: \.title)
    }

    /// Unsorted O(1) lookup of active non-agent sessions directly owned by `hub` (no sort or full scan).
    func indexedHubSessions(in hub: Hub) -> [ChatSession] {
        (sessionIndex.sessionsByHubID[hub.id] ?? []).filter { !hasVisibleSidechatParent($0) }
    }

    /// Unsorted O(1) lookup of active non-agent sessions directly owned by `studio`.
    func indexedStudioSessions(in studio: Studio) -> [ChatSession] {
        sessionIndex.sessionsByStudioID[studio.id] ?? []
    }

    /// O(1) lookup of active non-studio, non-agent sessions whose working/project/worktree folder
    /// equals `normalizedFolder` or lives inside it.
    func nonStudioSessions(underNormalizedFolder normalizedFolder: String) -> [ChatSession] {
        sessionIndex.nonStudioSessionsUnderFolder[normalizedFolder] ?? []
    }

    /// Active non-agent project sessions keyed by normalized folder path.
    var sidebarProjectsByNormalizedFolder: [String: ChatSession] {
        sessionIndex.sidebarProjectByFolder
    }

    @discardableResult
    func newChat(in hub: Hub, spaceFolder: String? = nil, backend: Backend? = nil) -> ChatSession {
        hub.ensureFolderStructure()
        let session = newChat(backend: backend, kind: .studios)
        session.record.hubID = hub.id
        session.record.hubFolder = hub.folder
        let workingFolder: String
        if let spaceFolder, !spaceFolder.isEmpty {
            let norm = Self.normalize(spaceFolder)
            session.record.studioWorkingFolder = norm
            workingFolder = norm
        } else {
            workingFolder = hub.folder
        }
        PermissionModes.applyNewStudioDefaults(to: &session.record, folder: workingFolder)
        session.record.codex?.folder = workingFolder
        session.onChange?(session)
        selectedID = session.id
        return session
    }

    /// Moves an existing session into `hub` (at Hub root when `spaceFolder` is nil, or inside a Space folder),
    /// keeping its visible history and syncing metadata cleanly to the background service.
    func move(_ session: ChatSession, toHub hub: Hub, spaceFolder: String?) {
        guard !session.isRunning else { return }
        hub.ensureFolderStructure()
        let oldFolder = session.record.boundFolder
        let workingFolder: String
        if let spaceFolder, !spaceFolder.isEmpty {
            let norm = Self.normalize(spaceFolder)
            session.record.studioWorkingFolder = norm
            workingFolder = norm
        } else {
            session.record.studioWorkingFolder = nil
            workingFolder = hub.folder
        }
        session.record.hubID = hub.id
        session.record.hubFolder = hub.folder
        session.record.projectFolder = nil
        session.record.studioID = nil
        session.record.studioFolder = nil
        session.record.chatCategoryID = nil
        session.record.codex?.folder = workingFolder
        if oldFolder != session.record.boundFolder {
            session.claudeWorkingFolderChanged()
        }
        session.onChange?(session)
        sessionIndexRevision += 1

        if let folder = session.record.studioWorkingFolder {
            let space = HubSpoke(kind: .project, target: folder)
            showHubs(selecting: hub.id)
            selectedID = session.id
            pendingSpaceMove = SpaceMove(hubID: hub.id, spaceID: space.id, threadID: session.id)
        }
    }
    /// Dedicated Agent sessions, kept separate from Projects, Studios, and Chats.
    var sidebarAgents: [ChatSession] {
        let agents = activeSessions.filter { session in
            session.record.agentID != nil && session.record.automationID == nil && !hasVisibleSidechatParent(session)
        }
        return ordered(agents, by: ProjectSort.currentForChats, name: \.title)
    }
    /// A Studio's chats in the order its sessions list shows them.
    func sortedChats(in studio: Studio) -> [ChatSession] {
        ordered(chats(in: studio), by: ProjectSort.currentForStudios, name: \.title)
    }
    var sidebarOrder: [ChatSession] {
        var ordered: [ChatSession] = []
        // Pinned threads lead, as they do in the sidebar.
        let pinned = pinnedThreads
        for thread in pinned {
            ordered += [thread] + sidechats(of: thread)
            for worktree in worktrees(of: thread) { ordered += [worktree] + sidechats(of: worktree) }
        }
        for project in sidebarProjects where !pinned.contains(where: { $0 === project }) {
            ordered += [project] + sidechats(of: project)
            for worktree in worktrees(of: project) { ordered += [worktree] + sidechats(of: worktree) }
        }
        for studio in activeStudios where studio.collapsed != true {
            for chat in sortedChats(in: studio) where !pinned.contains(where: { $0 === chat }) { ordered += studioFamily(of: chat) }
        }
        for chat in sidebarChats where !pinned.contains(where: { $0 === chat }) { ordered += [chat] + sidechats(of: chat) }
        for agent in sidebarAgents where !pinned.contains(where: { $0 === agent }) { ordered += [agent] + sidechats(of: agent) }
        return ordered
    }

    /// Older agent work has both a sidechat anchor and a report recipient.
    /// Ignore that old anchor without rewriting the saved conversation.
    func isAgentWork(_ chat: ChatSession) -> Bool {
        guard let id = chat.record.workOf else { return false }
        return sessionIndex.agentSessions.contains(id)
    }

    func hasVisibleSidechatParent(_ chat: ChatSession) -> Bool {
        guard let parent = chat.record.sidechatOf, !isAgentWork(chat) else { return false }
        return sessionIndex.activeByID[parent] != nil
    }

    func sidechats(of parent: ChatSession) -> [ChatSession] {
        (sessionIndex.sidechatsOf[parent.id] ?? []).sorted { $0.lastActivity > $1.lastActivity }
    }

    /// The active project session that owns this worktree, if any.
    func worktreeParent(of session: ChatSession) -> ChatSession? {
        guard let folder = session.record.worktreeOf else { return nil }
        guard let parent = sessionIndex.projectByFolder[Self.normalize(folder)],
              parent.id != session.id,
              parent.record.studioID == session.record.studioID else { return nil }
        return parent
    }

    /// The active parent session this thread nests inside: work thread, sidequest, sidechat, or worktree.
    func nestingParent(of session: ChatSession) -> ChatSession? {
        guard !isAgentWork(session) else { return nil }
        if let id = session.record.workOf ?? session.record.sidequestOf ?? session.record.sidechatOf,
           id != session.id, let parent = sessionIndex.activeByID[id] {
            return parent
        }
        return worktreeParent(of: session)
    }

    /// The top-level active ancestor this thread nests under (e.g. a worktree's sidechat resolves
    /// up to the project session so it isn't orphaned when the worktree nests inside the project).
    func nestingRoot(of session: ChatSession) -> ChatSession? {
        var current = nestingParent(of: session)
        guard current != nil else { return nil }
        var seen: Set<UUID> = [session.id]
        while let parent = current, seen.insert(parent.id).inserted, let higher = nestingParent(of: parent) {
            current = higher
        }
        return current
    }

    /// Worktrees, work threads, sidequests, and Sidechats live inside their parent's card.
    /// Once that parent is archived they get cards of their own again.
    func showsInsideParentCard(_ session: ChatSession) -> Bool {
        nestingParent(of: session) != nil
    }

    /// Every child shown inside this card (worktrees, work threads, sidequests, and Sidechats),
    /// in creation order.
    func childChats(of parent: ChatSession) -> [ChatSession] {
        let index = sessionIndex
        // A chat that is both (a sidequest under a Sidechat anchor) counts once, as a Sidechat.
        let sidequests = (index.sidequestsOf[parent.id] ?? []).filter { $0.record.sidechatOf == nil }
        let branches = parent.record.worktreeOf == nil ? worktrees(of: parent) : []
        let branchChildren = branches.flatMap { branch -> [ChatSession] in
            let quests = (index.sidequestsOf[branch.id] ?? []).filter { $0.record.sidechatOf == nil }
            return (index.sidechatsOf[branch.id] ?? []) + quests
        }
        var seen = Set<UUID>()
        let all = (index.sidechatsOf[parent.id] ?? []) + sidequests + branches + branchChildren
        return all.filter { $0.id != parent.id && seen.insert($0.id).inserted }
            .sorted { $0.record.createdAt < $1.record.createdAt }
    }

    /// The sidequests a chat started, oldest first.
    func sidequests(of parent: ChatSession) -> [ChatSession] {
        (sessionIndex.sidequestsOf[parent.id] ?? []).sorted { $0.record.createdAt < $1.record.createdAt }
    }

    @discardableResult
    func newSidechat(of parent: ChatSession) -> ChatSession {
        // Always anchor at the original parent; don't make a recursive tree of
        // temporary chats or resume either of its provider sessions.
        let anchor = parent.record.sidechatOf.flatMap { id in sessions.first { $0.id == id } } ?? parent
        let number = sessions.filter { $0.record.sidechatOf == anchor.id }.count + 1
        let record = ChatSession.sidechatRecord(of: parent, anchor: anchor, number: number)
        let chat = insertSession(record)
        selectedID = chat.id
        return chat
    }

    /// Sends `task` from `parent` to `backend` (defaulting to the other agent) as a sidequest.
    /// You stay in `parent`; the sidequest floats in its corner (SidequestWindows). Its answer
    /// comes back to `parent` by itself (see ChatSession+Sidequest).
    func newSidequest(of parent: ChatSession, task: String, backend: Backend? = nil) {
        let task = task.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !task.isEmpty else { return }
        let target = backend ?? parent.record.backend.other
        if RuntimeClient.usesDaemon {
            Task {
                do {
                    _ = try await RuntimeClient.shared.request("sidequest", body: [
                        "chatID": .string(parent.id.uuidString),
                        "task": .string(task),
                        "agent": .string(target.rawValue),
                    ])
                } catch { Diagnostics.note("Sidequest didn't start: \(error.localizedDescription)") }
            }
            return
        }
        let anchor = parent.record.sidechatOf.flatMap { id in sessions.first { $0.id == id } } ?? parent
        let number = sessions.filter { $0.record.sidechatOf == anchor.id }.count + 1
        let quest = insertSession(ChatSession.sidequestRecord(of: parent, anchor: anchor, number: number,
                                                              backend: target, task: task))
        quest.beginSidequest(from: parent)
    }

    /// A work thread of `front` (plans/work-threads.md), as the service builds them: what
    /// WorkThreadStore uses when this app runs its own conversations.
    func newWorkThread(of front: ChatSession, title: String, destination: WorkDestination? = nil) throws -> ChatSession {
        let anchor = front.record.sidechatOf.flatMap { id in sessions.first { $0.id == id } } ?? front
        return insertSession(ChatSession.workThreadRecord(of: front, anchor: anchor, title: title, destination: destination))
    }

    /// "Start a Work Thread" from a session's menu: the service starts it (its brief is its
    /// first message) and you stay where you are. Throws what the service says, for the sheet to show.
    func startWorkThread(of front: ChatSession, title: String, brief: String, agent: Backend?) async throws {
        var body: [String: JSON] = ["action": "start", "chatID": .string(front.id.uuidString), "title": .string(title), "brief": .string(brief)]
        if let agent { body["agent"] = .string(agent.rawValue) }
        if RuntimeClient.usesDaemon {
            _ = try await RuntimeClient.shared.request("work", body: .object(body), timeout: .seconds(30))
            return
        }
        _ = try WorkThreadStore.shared.startWork(from: front, .init(title: title, brief: brief, agent: agent?.rawValue), source: "you")
    }

    /// The work threads `front` started, newest first: open ones, and those done this week.
    func workThreads(of front: ChatSession) -> [ChatSession] {
        guard front.record.agentID == nil else { return [] }
        let now = Date()
        return sessions.filter { session in
            session.record.workOf == front.id && session.record.archivedAt.map { now.timeIntervalSince($0) < WorkThreadStore.doneWindow } ?? true
        }
        .sorted { $0.record.createdAt > $1.record.createdAt }
    }

    /// "Do that on the PC" from the session menu: the service sends `files` to Shelby-PC and
    /// starts the errand there (see DaemonContext.newPCErrand). Needs the background service.
    func newPCErrand(of parent: ChatSession, task: String, files: [String], backend: Backend?) {
        let task = task.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !task.isEmpty else { return }
        guard RuntimeClient.usesDaemon else { parent.notice("Sending work to \(RemoteMachine.pc.name) needs Chatterbox's background service."); return }
        Task {
            var body: [String: JSON] = ["chatID": .string(parent.id.uuidString), "task": .string(task), "files": .array(files.map(JSON.string))]
            if let backend { body["agent"] = .string(backend.rawValue) }
            do { _ = try await RuntimeClient.shared.request("pcErrand", body: .object(body), timeout: .seconds(600)) }
            catch { parent.notice("Couldn't send it to \(RemoteMachine.pc.name): \(error.localizedDescription)") }
        }
    }

    /// Send Back: the sidequest's newest reply goes to the chat it came from.
    func returnSidequest(_ quest: ChatSession) {
        if RuntimeClient.usesDaemon {
            RuntimeClient.shared.command("returnSidequest", body: ["chatID": .string(quest.id.uuidString)])
        } else if let parent = quest.record.sidequestOf.flatMap({ id in sessions.first { $0.id == id } }) {
            quest.returnSidequest(to: parent)
        }
    }

    /// Every tag in use, for the Tags menu.
    var allTags: [String] { sessionIndex.tags }

    /// Moves the selection up or down the sidebar, wrapping around.
    func selectAdjacentChat(_ offset: Int) {
        let order = sidebarOrder
        guard !order.isEmpty else { return }
        let current = order.firstIndex { $0.id == selectedID } ?? 0
        selectedID = order[(current + offset + order.count) % order.count].id
    }
    var archivedSessions: [ChatSession] { sessionIndex.archived }

    func archivedSessions(matching query: String) -> [ChatSession] {
        let words = query.split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return archivedSessions }
        return archivedSessions.filter { session in
            let preview = session.listSummary?.preview
                ?? session.items.last(where: { $0.kind == .assistant || $0.kind == .user })?.text ?? ""
            let text = ([session.title, session.projectName, studio(for: session)?.name ?? "", preview] + session.tags).joined(separator: " ")
            return words.allSatisfy { text.localizedStandardContains($0) }
        }
    }

    @ObservationIgnored private let directory: URL
    @ObservationIgnored private var legacyOwnership: RuntimeOwnership?
    @ObservationIgnored private var projecting = false
    @ObservationIgnored private var refreshTasks: [UUID:Task<Void,Never>] = [:]
    @ObservationIgnored private var refreshAgain: Set<UUID> = []

    var selected: ChatSession? { sessions.first { $0.id == selectedID } }

    /// Chats with changes not yet written, saved together shortly after (see `scheduleSave`).
    @ObservationIgnored private var unsaved: Set<UUID> = []
    /// Each chat's latest message from you when it last moved to the top. A chat moves up
    /// when you send it something, not on every save, so two chats replying at once don't
    /// keep swapping places.
    @ObservationIgnored private var orderedAtMessage: [UUID: UUID] = [:]
    /// Change counters for the iPhone app, so it only fetches what changed.
    @ObservationIgnored private(set) var companionListRevision = 0
    @ObservationIgnored private var companionRevisions: [UUID: Int] = [:]

    func companionRevision(of id: UUID) -> Int { companionRevisions[id] ?? 0 }
    @ObservationIgnored private var saveSoonScheduled = false
    @ObservationIgnored private var saveLaterScheduled = false

    /// Settings > General: when off, quitting stops any reply still running.
    static let keepRepliesRunningKey = "keepRepliesRunning"
    static var keepRepliesRunning: Bool { AppPreferences.defaults.object(forKey: keepRepliesRunningKey) as? Bool ?? true }

    init() {
        // CHATTERBOX_DATA_DIR keeps tests away from the user's real chats.
        if let dir = ProcessInfo.processInfo.environment["CHATTERBOX_DATA_DIR"], !dir.isEmpty {
            directory = URL(fileURLWithPath: dir, isDirectory: true).appendingPathComponent("Conversations", isDirectory: true)
        } else {
            directory = Flavor.current.dataDirectory.appendingPathComponent("Conversations", isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // The UI can crash or hang even when the daemon owns its conversations.
        Diagnostics.shared.start()
        // Before the service branch below, which returns early: the app's own notes (timeouts,
        // slow replies, hosts) reach Settings → Diagnostics either way.
        RuntimeHooks.note = { Diagnostics.note($0) }
        RuntimeClient.chatName = { [weak self] id in
            self?.sessions.first { $0.id == id }.map { $0.record.projectFolder != nil ? $0.projectName : $0.title }
        }
        if RuntimeClient.usesDaemon {
            // Changes not confirmed before the last quit go again, and show meanwhile.
            let outbox = RuntimeOutbox.shared
            outbox.file = directory.deletingLastPathComponent().appendingPathComponent("mac-outbox.json")
            outbox.localRecord = { [weak self] id in self?.sessions.first { $0.id == id }?.record }
            outbox.onSettled = { [weak self] id in self?.refreshSession(id, immediately: true) }
            outbox.load()
            restoreNavigationCache()
            sessionLoadStatus = sessions.isEmpty ? "Connecting to background service…" : "Updating sessions…"
            RuntimeClient.shared.onEvent = { [weak self] event in self?.runtimeEvent(event) }
            RuntimeClient.shared.start()
            NotificationCenter.default.addObserver(forName:NSApplication.willTerminateNotification,object:nil,queue:.main){[weak self] _ in MainActor.assumeIsolated{self?.applicationWillTerminate()}}
            return
        }
        // Updated legacy fixtures must never write a store already owned by a daemon.
        do {
            guard !FileManager.default.fileExists(atPath:directory.deletingLastPathComponent().appendingPathComponent("runtime-owner.json").path) else{throw RuntimeFailure("This conversation store belongs to the background service")}
            legacyOwnership = try RuntimeOwnership(root: directory.deletingLastPathComponent())
        }
        catch { Diagnostics.note(error.localizedDescription);return }
        #if DEBUG
        // Tests: open a chat some seconds after launch, like clicking it ("8:<chat id>").
        if let spec = ProcessInfo.processInfo.environment["CHATTERBOX_TEST_OPEN_AFTER"], let colon = spec.firstIndex(of: ":"),
           let seconds = Double(spec[..<colon]), let id = UUID(uuidString: String(spec[spec.index(after: colon)...])) {
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in self?.selectedID = id }
        }
        #endif
        loadStudios()
        loadHubs()
        loadChatCategories()
        // Studios made before design.md existed get one (never overwriting).
        for studio in studios where studio.archivedAt == nil { studio.ensureDesignFile() }
        defer {
            // The order chats load in stands until you next write to one.
            for session in sessions { orderedAtMessage[session.id] = session.items.last { $0.kind == .user }?.id }
        }
        PinStore.shared.showPage = { [weak self] url in self?.openPage(url) }
        CompanionServer.shared.model = self
        if CompanionServer.shared.isEnabled { CompanionServer.shared.start() }
        // Chats look their Studio and Hubs up when they talk to their agent.
        ChatSession.studioLookup = { [weak self] id in self?.studio(id) }
        Hubs.lookup = { [weak self] in self?.hubs ?? [] }
        SpaceMain.sessions = { [weak self] in self?.sessions ?? [] }
        RuntimeHooks.clearSuggestions = { NextSteps.shared.clear($0) }
        RuntimeHooks.turnEnded = { session in
            NextSteps.shared.turnEnded(session, commands: session.availableSlashCommands)
            if let parent = session.record.sidequestOf {
                DispatchQueue.main.async { [weak self] in session.sidequestTurnEnded(parent: self?.sessions.first { $0.id == parent }) }
            }
            if let front = session.record.workOf {
                DispatchQueue.main.async { [weak self] in session.workTurnEnded(front: self?.sessions.first { $0.id == front }) }
            }
            if session.automaticTurn { session.automaticTurn = false }
        }
        load()
        KeepAwake.shared.apply()
        if activeSessions.isEmpty { newChat() } else { selectedID = activeSessions.first?.id }
        Task { await resumeBackgroundReplies() }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.applicationWillTerminate() }
        }
    }

    /// Replies keep running in the background host after the app quits, unless turned off.
    private func applicationWillTerminate() {
        Diagnostics.shared.stop()
        if RuntimeClient.usesDaemon {
            if !Self.keepRepliesRunning {for session in sessions where session.isRunning {session.interrupt()}}
            return
        }
        for session in sessions { session.killShellJobs() }
        saveUnsaved()
        guard !Self.keepRepliesRunning else { return }
        for session in sessions { session.claudeProcess?.terminate() }
        for codex in CodexAppServer.all { codex.terminate() }
    }

    /// A new session waiting for its name (ContentView asks): in a Studio or on its own.
    struct NewSessionRequest: Identifiable {
        let id = UUID()
        var studio: UUID?
        var backend: Backend?
        /// A project's new session: a Sidechat of this one.
        var sidechatOf: UUID? = nil
        /// Optional superficial category for a new standalone Chat.
        var chatCategoryID: UUID? = nil
        var hubID: UUID? = nil
        var spaceFolder: String? = nil
    }
    var namingNewSession: NewSessionRequest?

    /// What New Chat and the + buttons do: ask for a name first (it can be left empty).
    func askNewChat(in hub: Hub, spaceFolder: String? = nil) {
        namingNewSession = NewSessionRequest(hubID: hub.id, spaceFolder: spaceFolder)
    }

    func askNewChat(in studio: Studio? = nil, backend: Backend? = nil, categoryID: UUID? = nil) {
        namingNewSession = NewSessionRequest(studio: studio?.id, backend: backend, chatCategoryID: categoryID)
    }

    /// A project's new session (New Sidechat), asked for the same way.
    func askNewSidechat(of parent: ChatSession) {
        namingNewSession = NewSessionRequest(studio: nil, backend: nil, sidechatOf: parent.id)
    }

    /// Starts the session asked for, named if a name was given.
    @discardableResult func startNewSession(_ request: NewSessionRequest, name: String) -> ChatSession {
        let session: ChatSession
        if let parent = request.sidechatOf.flatMap({ id in sessions.first { $0.id == id } }) {
            session = newSidechat(of: parent)
        } else if let destination = hub(request.hubID) {
            session = newChat(in: destination, spaceFolder: request.spaceFolder, backend: request.backend)
        } else {
            session = request.studio.flatMap(studio).map { newChat(in: $0, backend: request.backend) } ?? newChat(backend: request.backend)
        }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { session.setTitle(trimmed) }
        if let catID = request.chatCategoryID, session.isStandaloneChat {
            setChatCategory(session, to: catID)
        }
        return session
    }

    /// A new session starts on the model and effort `kind` last used (see ModelSelection).
    @discardableResult
    func newChat(backend: Backend? = nil, kind: SessionKind = .chats) -> ChatSession {
        let session = makeNewChat(backend: backend)
        ModelSelection.startLikeLast(session, kind: kind, requested: backend)
        return session
    }

    private func makeNewChat(backend: Backend?) -> ChatSession {
        let defaults = AppPreferences.defaults
        let backend = backend ?? Backend(rawValue: defaults.string(forKey: "defaultBackend") ?? "") ?? .claude
        if let empty = sessions.first(where: { !$0.hasMessages && !$0.isRunning && $0.record.projectFolder == nil && $0.record.studioID == nil && $0.record.archivedAt == nil && !carriesUserIntent($0.record) }) {
            empty.setBackend(backend)
            selectedID = empty.id
            return empty
        }
        var record = ConversationRecord(
            model: defaults.string(forKey: "defaultModel") ?? "default",
            effort: defaults.string(forKey: "defaultEffort") ?? "",
            personality: Personality(rawValue: defaults.string(forKey: "defaultPersonality") ?? "") ?? .friendly
        )
        record.claudeMode = PermissionModes.defaultClaude
        if backend == .codex {
            record.codex = CodexSettings(
                folder: defaults.string(forKey: "codexFolder") ?? NSHomeDirectory(),
                canEdit: false,
                mode: PermissionModes.defaultCodex
            )
            record.codex?.model = defaults.string(forKey: "codexDefaultModel").flatMap { $0.isEmpty ? nil : $0 }
            record.codex?.effort = defaults.string(forKey: "codexDefaultEffort").flatMap { $0.isEmpty ? nil : $0 }
        }
        let session = makeSession(record)
        sessions.insert(session, at: 0)
        selectedID = session.id
        return session
    }

    /// Hides a chat from the main lists and stops its agent. Nothing is removed; a project
    /// chat keeps its folder, and opening that folder again brings the chat back.
    func archive(_ session: ChatSession) {
        guard !session.record.isMainChatterboxThread else { return }
        let discardEmpty = !session.hasMessages && session.record.projectFolder == nil && session.record.sidechatOf == nil && session.record.agentID == nil
        if selectedID == session.id {
            let home = showingHome, hubsOpen = showingHubs, activity = showingActivity, automations = showingAutomations, commandCenter = showingCommandCenter, archive = showingArchive
            selectedID = nil
            selectionClearedByArchive = true
            showingHome = home; showingHubs = hubsOpen; showingActivity = activity; showingAutomations = automations; showingCommandCenter = commandCenter; showingArchive = archive
        }
        if discardEmpty { return delete(session, selectingReplacement: false) }
        session.shutdown()
        session.setArchived(true)
    }

    func unarchive(_ session: ChatSession) {
        if let studio = studio(for: session), studio.archivedAt != nil { unarchiveStudio(studio.id) }
        session.setArchived(false)
        selectedID = session.id
    }

    func delete(_ session: ChatSession, selectingReplacement: Bool = true) {
        guard !session.record.isMainChatterboxThread else { return }
        if RuntimeClient.usesDaemon {
            RuntimeOutbox.shared.delete(session.id)
            // Gone from the lists now, not after the service's next full chat list (seconds
            // when it's busy). If the delete fails, that list brings the chat back.
            sessions.removeAll { $0.id == session.id }
            if selectingReplacement, selectedID == session.id { selectedID = activeSessions.first?.id }
            return
        }
        session.shutdown()
        unsaved.remove(session.id)
        // A fork shares its original's attachment files; keep any another chat still shows.
        let inUse = Set(sessions.filter { $0.id != session.id }.flatMap(\.allAttachments).map(\.path))
        Attachments.remove(session.allAttachments.filter { !inUse.contains($0.path) })
        sessions.removeAll { $0.id == session.id }
        try? FileManager.default.removeItem(at: fileURL(session.id))
        if selectingReplacement, selectedID == session.id { selectedID = activeSessions.first?.id }
        if selectingReplacement, activeSessions.isEmpty { newChat() }
    }

    // MARK: - Projects

    static func normalize(_ folder: String) -> String {
        RuntimePaths.normalize(folder)
    }

    /// The chat bound to `folder`, if any. Each folder has at most one.
    func session(boundTo folder: String) -> ChatSession? {
        let target = Self.normalize(folder)
        return sessions.first { ($0.record.projectFolder ?? $0.record.convertedProjectFolder).map(Self.normalize) == target }
    }

    /// Binds `session` to `folder`, unless another chat already owns it; that chat is returned instead.
    @discardableResult
    func bind(_ session: ChatSession, to folder: String) -> ChatSession? {
        if let owner = self.session(boundTo: folder), owner.id != session.id { return owner }
        session.bindProject(Self.normalize(folder))
        return nil
    }

    // MARK: - Worktrees

    /// A project's worktree chats, newest first.
    func worktrees(of project: ChatSession) -> [ChatSession] {
        guard let folder = (project.record.projectFolder ?? project.record.convertedProjectFolder).map(Self.normalize) else { return [] }
        return (sessionIndex.worktreesOf[folder] ?? []).filter { $0.record.studioID == project.record.studioID }
            .sorted { $0.record.createdAt > $1.record.createdAt }
    }

    struct WorktreeError: LocalizedError {
        var message: String
        var errorDescription: String? { message }

        /// Git's reason, not its progress chatter ("Preparing worktree…").
        static func git(_ output: Git.Output) -> WorktreeError {
            let text = output.err.isEmpty ? output.out : output.err
            let reasons = text.split(separator: "\n").filter { $0.hasPrefix("fatal:") || $0.hasPrefix("error:") }
            let message = reasons.isEmpty ? text : reasons.joined(separator: "\n")
            return WorktreeError(message: message.replacingOccurrences(of: "fatal: ", with: "").replacingOccurrences(of: "error: ", with: ""))
        }
    }

    /// Makes a git worktree of `project` on a new branch, beside the repo
    /// (Chatterbox → Chatterbox-<branch>), and a chat that works in it, with the same agent.
    @discardableResult
    func newWorktree(of project: ChatSession, name: String) async throws -> ChatSession {
        guard let main = project.record.projectFolder else { throw WorktreeError(message: "That session isn't a project.") }
        let branch = name.lowercased()
            .replacingOccurrences(of: "[^a-z0-9._/-]+", with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-./"))
        guard !branch.isEmpty else { throw WorktreeError(message: "Give the worktree a name, like \u{201C}new-sidebar\u{201D}.") }
        let root = await Git.git(["rev-parse", "--show-toplevel"], in: main)
        guard root.status == 0, !root.out.isEmpty else { throw WorktreeError(message: "\(project.projectName) isn't a git repository.") }
        let repo = URL(fileURLWithPath: root.out)
        let base = repo.deletingLastPathComponent().appendingPathComponent(repo.lastPathComponent + "-" + branch.replacingOccurrences(of: "/", with: "-"))
        var path = base.path
        var n = 2
        while FileManager.default.fileExists(atPath: path) { path = base.path + "-\(n)"; n += 1 }
        // A new branch from where main is now; an existing branch is checked out as it is.
        let exists = await Git.git(["rev-parse", "--verify", "--quiet", "refs/heads/" + branch], in: main).status == 0
        let add = await Git.git(["worktree", "add", path] + (exists ? [branch] : ["-b", branch]), in: main)
        guard add.status == 0 else { throw WorktreeError.git(add) }
        let chat = newChat(backend: project.record.backend)
        chat.bindProject(Self.normalize(path))
        chat.record.worktreeOf = Self.normalize(main)
        chat.record.worktreeBranch = branch
        chat.setProjectNickname(branch)
        chat.setTitle(branch)
        selectedID = chat.id
        return chat
    }

    /// Removes the worktree folder (git refuses if it has uncommitted changes) and archives
    /// its chat. The branch is kept, so nothing committed is lost.
    func removeWorktree(_ chat: ChatSession) async throws {
        guard let path = chat.record.projectFolder, let main = chat.record.worktreeOf else { return }
        if FileManager.default.fileExists(atPath: path) {
            let remove = await Git.git(["worktree", "remove", path], in: main)
            guard remove.status == 0 else {
                throw WorktreeError(message: WorktreeError.git(remove).message
                                    + "\n\nCommit or discard its changes first, then try again.")
            }
        }
        if selectedID == chat.id, let project = session(boundTo: main) { selectedID = project.id }
        archive(chat)
    }

    /// Opens the folder's chat, creating one if the folder doesn't have one yet.
    func openProject(_ folder: String, backend: Backend? = nil) {
        if let existing = session(boundTo: folder) {
            if existing.record.archivedAt != nil { existing.setArchived(false) }
            selectedID = existing.id
            return
        }
        let session = newChat(backend: backend, kind: .projects)
        session.bindProject(Self.normalize(folder))
    }

    /// O(1) session lookup by UUID via `SessionIndex` (includes active and archived sessions).
    func session(id: UUID) -> ChatSession? {
        sessionIndex.allByID[id]
    }

    /// The chat whose project folder is a clone of `repo` ("owner/name").
    func session(forRepo repo: String) -> ChatSession? {
        sessions.first { $0.record.githubRepo?.lowercased() == repo.lowercased() }
    }

    /// Reads each active project's git remote at launch, deduplicated by folder so multiple
    /// threads in the same repo don't spawn redundant git commands.
    func refreshProjectRepos() async {
        var byFolder: [String: [ChatSession]] = [:]
        var folderOrder: [String] = []
        for session in sessions where session.record.archivedAt == nil {
            guard let raw = session.record.projectFolder else { continue }
            let folder = Self.normalize(raw)
            if byFolder[folder] == nil { folderOrder.append(folder) }
            byFolder[folder, default: []].append(session)
        }
        for folder in folderOrder {
            await GitStatusStore.shared.refresh(folder)
            let status = GitStatusStore.shared.status(for: folder)
            for session in byFolder[folder] ?? [] {
                session.updateGitHubRepo(from: status)
            }
        }
    }

    /// The folder the selected chat works in: its project, or else the working folder.
    var selectedFolder: String? {
        guard let session = selected else { return nil }
        return session.record.boundFolder ?? session.record.codex?.folder
            ?? AppPreferences.defaults.string(forKey: "codexFolder") ?? NSHomeDirectory()
    }

    /// Opens a Terminal window in the selected chat's folder.
    func openTerminal() {
        guard let folder = selectedFolder else { return }
        openTerminal(at: folder)
    }

    /// Where New Project puts folders: the last place used, or wherever most projects are.
    var newProjectLocation: String {
        if let saved = AppPreferences.defaults.string(forKey: "newProjectLocation"), FileManager.default.fileExists(atPath: saved) {
            return saved
        }
        let parents = sessions.compactMap(\.record.projectFolder).map { ($0 as NSString).deletingLastPathComponent }
        let counts = Dictionary(parents.map { ($0, 1) }, uniquingKeysWith: +)
        return counts.max { $0.value < $1.value }?.key ?? NSHomeDirectory()
    }

    /// A folder name from a project name; slashes and colons can't be in one.
    static func folderName(for name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
    }

    /// Makes a new project folder (and a git repository in it, if asked) and opens its chat.
    func createProject(named name: String, in parent: String, gitInit: Bool) async throws {
        let folder = (parent as NSString).appendingPathComponent(Self.folderName(for: name))
        guard !FileManager.default.fileExists(atPath: folder) else {
            throw ClaudeCodeError(message: "\((folder as NSString).abbreviatingWithTildeInPath) already exists.")
        }
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        if gitInit {
            let result = await Git.run("/usr/bin/git", ["init", "--quiet"], in: folder)
            if result.status != 0 { NSLog("Chatterbox: git init failed in \(folder): \(result.err)") }
        }
        AppPreferences.defaults.set(parent, forKey: "newProjectLocation")
        openProject(folder)
    }

    func chooseAndOpenProject() {
        if let folder = FolderPicker.choose(startingAt: nil, message: "Choose a project folder. Its session opens, or a new one starts.") {
            openProject(folder)
        }
    }

    // MARK: - Persistence

    /// Adds a chat made from a finished record (a fork) and saves it.
    func insertSession(_ record: ConversationRecord) -> ChatSession {
        let session = makeSession(record)
        sessions.insert(session, at: 0)
        scheduleSave(session, soon: true)
        return session
    }

    private func makeSession(_ record: ConversationRecord) -> ChatSession {
        let session = ChatSession(record: record)
        if RuntimeClient.usesDaemon {
            bindProjection(session)
            if !projecting {
                var base = record; base.items = []; serviceBase[record.id] = base
                RuntimeOutbox.shared.enqueue(record.id, op: "create", value: (try? .value(record)) ?? .null)
            }
            return session
        }
        session.onChange = { [weak self] session in
            self?.scheduleSave(session, soon: true)
        }
        session.onStreamed = { [weak self] session in self?.scheduleSave(session, soon: false) }
        return session
    }

    /// Saves are batched and always run between two agent output lines, so each saved record
    /// matches how far its agent's output was read. Changes save on the next turn of the run
    /// loop; streamed text at most once a second.
    private func scheduleSave(_ session: ChatSession, soon: Bool) {
        if RuntimeClient.usesDaemon {return}
        companionListRevision += 1
        companionRevisions[session.id, default: 0] += 1
        unsaved.insert(session.id)
        if soon {
            guard !saveSoonScheduled else { return }
            saveSoonScheduled = true
            DispatchQueue.main.async { [weak self] in
                self?.saveSoonScheduled = false
                self?.saveUnsaved()
            }
        } else {
            guard !saveLaterScheduled else { return }
            saveLaterScheduled = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                self?.saveLaterScheduled = false
                self?.saveUnsaved()
            }
        }
    }

    private func saveUnsaved() {
        guard !unsaved.isEmpty else { return }
        let ids = unsaved
        unsaved = []
        for session in sessions where ids.contains(session.id) { save(session) }
        // After the chats, so each chat's saved state is at least as far along as this.
        for codex in CodexAppServer.all where codex.isRunning { codex.saveResumeState() }
    }

    /// Reattaches chats to replies that kept running (or finished) while the app was closed.
    /// Runs once at launch; without a host running there's nothing to find.
    private func resumeBackgroundReplies() async {
        let linked = sessions.filter(\.awaitingHostResume)
        let processes = (try? await HostClient.shared.list()) ?? []
        for session in linked {
            session.resumeFromHost(processes)
            scheduleSave(session, soon: true)
        }
        for codex in CodexAppServer.all { codex.resume(processes) }
        // Logs of ended processes no chat points at anymore. Running ones are left alone: the
        // host lets an agent go once it's idle with no app attached.
        var known = Set(sessions.compactMap { $0.claudeProcess?.hostID })
        for codex in CodexAppServer.all { if let id = codex.hostID { known.insert(id) } }
        for process in processes where !process.running && !known.contains(process.id) {
            HostClient.shared.forget(id: process.id)
        }
    }

    private var studiosFile: URL { directory.deletingLastPathComponent().appendingPathComponent("Studios.json") }

    func saveStudios() {
        if RuntimeClient.usesDaemon {RuntimeOutbox.shared.enqueue(nil,op:"studios",value:(try? .value(studios)) ?? []);return}
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        do {
            try encoder.encode(studios).write(to: studiosFile, options: .atomic)
        } catch {
            NSLog("Chatterbox: failed to save Studios: \(error)")
        }
    }

    private func loadStudios() {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        studios = (try? Data(contentsOf: studiosFile)).flatMap { try? decoder.decode([Studio].self, from: $0) } ?? []
    }

    /// A new Space in a Hub (Hub.createSpace), saved. The Mac's Add Space and Move sheets and,
    /// in-process, the phone's POST /v1/hubs/<id>/spaces all come here.
    @discardableResult
    func createSpace(named name: String, role: String? = nil, inHub id: UUID) throws -> HubSpoke {
        guard let index = hubs.firstIndex(where: { $0.id == id }), hubs[index].archivedAt == nil else {
            throw Hub.SpaceCreationError(message: "That Hub is gone.")
        }
        let spoke = try hubs[index].createSpace(named: name, role: role)
        saveHubs()
        return spoke
    }

    func saveHubs() {
        if RuntimeClient.usesDaemon {
            RuntimeOutbox.shared.enqueue(nil, op: "hubs", value: (try? .value(hubs)) ?? [])
            return
        }
        do {
            try Hubs.save(hubs, to: directory.deletingLastPathComponent())
        } catch {
            NSLog("Chatterbox: failed to save Hubs: \(error)")
        }
    }

    private func loadHubs() {
        hubs = Hubs.load(from: directory.deletingLastPathComponent())
    }

    func saveChatCategories() {
        if RuntimeClient.usesDaemon {
            RuntimeOutbox.shared.enqueue(nil, op: "chatCategories", value: (try? .value(chatCategories)) ?? [:])
            return
        }
        do {
            try ChatCategories.save(chatCategories, to: directory.deletingLastPathComponent())
        } catch {
            NSLog("Chatterbox: failed to save ChatCategories: \(error)")
        }
    }

    private func loadChatCategories() {
        chatCategories = ChatCategories.load(from: directory.deletingLastPathComponent())
    }

    private func fileURL(_ id: UUID) -> URL {
        directory.appendingPathComponent("\(id.uuidString).json")
    }

    /// Whether an empty chat holds something the user chose, so it's kept across a relaunch:
    /// a project or Studio, a name, tags, an archive, or an agent, model, effort or mode that
    /// differs from what a new chat starts with. An untouched "New chat" isn't kept.
    private func carriesUserIntent(_ record: ConversationRecord) -> Bool {
        if record.projectFolder != nil || record.studioID != nil || record.hubID != nil || record.chatFolder != nil || record.chatCategoryID != nil || record.worktreeOf != nil || record.sidechatOf != nil || record.agentID != nil || record.archivedAt != nil { return true }
        if record.title != "New chat" || !(record.tags ?? []).isEmpty { return true }
        let defaults = AppPreferences.defaults
        let backend = Backend(rawValue: defaults.string(forKey: "defaultBackend") ?? "") ?? .claude
        if record.backend != backend { return true }
        if record.model != (defaults.string(forKey: "defaultModel") ?? "default") { return true }
        if record.effort != (defaults.string(forKey: "defaultEffort") ?? "") { return true }
        if record.personality != (Personality(rawValue: defaults.string(forKey: "defaultPersonality") ?? "") ?? .friendly) { return true }
        if record.claudeModeID != PermissionModes.defaultClaude || record.claudeFastMode == true { return true }
        if record.remoteControl != nil || record.currentIssue != nil { return true }
        if let codex = record.codex {
            let model = defaults.string(forKey: "codexDefaultModel").flatMap { $0.isEmpty ? nil : $0 }
            let effort = defaults.string(forKey: "codexDefaultEffort").flatMap { $0.isEmpty ? nil : $0 }
            if codex.modeID != PermissionModes.defaultCodex || codex.model != model || codex.effort != effort
                || codex.fastMode == true || codex.route != nil { return true }
        }
        return false
    }

    private func save(_ session: ChatSession) {
        Attention.shared.update(session, model: self)
        guard !session.items.isEmpty || carriesUserIntent(session.record) else { return }
        session.prepareForSave()
        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            try encoder.encode(session.record).write(to: fileURL(session.id), options: .atomic)
        } catch {
            NSLog("Chatterbox: failed to save conversation: \(error)")
        }
        // Saved, so the host may trim that much of a long log.
        if let link = session.record.claudeHost, HostClient.shared.isConnected {
            HostClient.shared.ack(id: link.processID, offset: link.offset)
        }
        // The chat you last wrote to goes to the top.
        let lastMessage = session.items.last { $0.kind == .user }?.id
        if let lastMessage, orderedAtMessage[session.id] != lastMessage {
            orderedAtMessage[session.id] = lastMessage
            if let index = sessions.firstIndex(where: { $0.id == session.id }), index != 0, !sessions[0].items.isEmpty {
                sessions.move(fromOffsets: IndexSet(integer: index), toOffset: 0)
            }
        }
    }

    private func load() {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        sessions = files.filter { $0.pathExtension == "json" }
            .compactMap { try? decoder.decode(ConversationRecord.self, from: Data(contentsOf: $0)) }
            .map { record in
                var record = record
                for index in record.items.indices { record.items[index].queued = nil }
                _ = record.adoptAsSidequestIfAutomationRun()
                return record
            }
            .sorted { $0.updatedAt > $1.updatedAt }
            .map { record in
                let session = makeSession(record)
                // A chat whose agent may still be running in the background host keeps its
                // pending requests and running rows until `resumeBackgroundReplies` checks.
                // Otherwise requests from a previous run can't be answered anymore.
                if session.hasHostLinks { session.awaitingHostResume = true } else { session.settleInterruptedWork() }
                return session
            }
    }
    private func bindProjection(_ session: ChatSession) {
        let chatID=session.id
        session.remoteCommand = { [weak session] operation, payload in
            var body=payload.object ?? [:];body["chatID"] = .string(chatID.uuidString)
            // Settings, the Brief, archiving and Remote Control are kept until the service has
            // them (RuntimeOutbox), and show here meanwhile.
            if let session, Self.outboxOperations.contains(operation) { Self.enqueue(operation, payload, for: session); return }
            guard operation=="setDraft" else { RuntimeClient.shared.command(operation,body:.object(body)); return }
            // A draft counts as saved only once the service confirms this exact text.
            let text=payload["text"]?.string
            Task {
                do {
                    _ = try await RuntimeClient.shared.request(operation,body:.object(body))
                    if let session, session.draft==text { session.draftUnsynced=false }
                } catch {
                    NSLog("Chatterbox: draft not saved yet; will resend: \(error.localizedDescription)")
                }
            }
        }
        session.onChange = { [weak self] changed in
            guard let self, !self.projecting else{return}
            self.metadataChanged(changed)
        }
    }
    private static let outboxOperations: Set<String> = ["settings", "setBrief", "archive", "remoteControl"]
    /// Settings fields that show on the record as they are (others the service works out).
    private static let shownSettings: Set<String> = ["model", "effort", "personality"]
    private static func enqueue(_ operation: String, _ payload: JSON, for session: ChatSession) {
        let outbox = RuntimeOutbox.shared
        switch operation {
        case "settings":
            let values = payload.object ?? [:]
            var overlays: [String: [String: JSON]] = [:]
            for (key, value) in values where shownSettings.contains(key) { overlays[key] = [key: value] }
            if !overlays.isEmpty, let shown = session.record.merging(overlays.values.reduce(into: [:]) { $0.merge($1) { $1 } }) { session.record = shown }
            outbox.enqueue(session.id, op: operation, values: values, overlays: overlays)
        case "setBrief":
            let text = payload["brief"]?.string ?? ""
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            session.record.brief = trimmed.isEmpty ? nil : trimmed
            outbox.enqueue(session.id, op: operation, value: .string(text), overlay: ["brief": trimmed.isEmpty ? .null : .string(trimmed)])
        case "archive":
            let archived = payload["archived"]?.bool ?? true
            let date: JSON = archived ? ((try? .value(session.record.archivedAt ?? Date())) ?? .string("")) : .null
            outbox.enqueue(session.id, op: operation, value: .bool(archived), overlay: ["archivedAt": date])
        case "remoteControl":
            let on = payload["enabled"]?.bool ?? false
            session.record.remoteControl = on
            outbox.enqueue(session.id, op: operation, value: .bool(on), overlay: ["remoteControl": .bool(on)])
        default: break
        }
    }
    /// The service's copy of each session's metadata (as its last update had it), to tell what
    /// changed here. Only those fields are sent: the rest may be stale.
    @ObservationIgnored private var serviceBase: [UUID: ConversationRecord] = [:]
    private func metadataChanged(_ session: ChatSession) {
        let outbox = RuntimeOutbox.shared
        let current = session.record.metadataFields()
        let base = serviceBase[session.id]?.metadataFields() ?? [:]
        // Fields a pending setting shows (its model, say) go with that setting.
        let covered = outbox.overlayKeys(session.id, excluding: "metadata")
        var changes: [String: JSON] = [:]
        for key in ConversationRecord.metadataKeys where !covered.contains(key) {
            let now = current[key] ?? .null
            let known = outbox.value(session.id, op: "metadata", key: key) ?? base[key] ?? .null
            if now != known { changes[key] = now }
        }
        outbox.enqueue(session.id, op: "metadata", values: changes, overlays: Dictionary(uniqueKeysWithValues: changes.map { ($0.key, [$0.key: $0.value]) }))
    }
    @ObservationIgnored private var projectionRevisions: [UUID: Int] = [:]
    @ObservationIgnored private var navigationSaveDue: ContinuousClock.Instant?
    @ObservationIgnored private var navigationStates: [UUID: RuntimeChatState] = [:]
    @ObservationIgnored private var restoringNavigation = false
    @ObservationIgnored private var transcriptReaders: [UUID: Int] = [:]
    @ObservationIgnored private var historyTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var historyTaskTokens: [UUID: UUID] = [:]
    @ObservationIgnored private var navigationSave: Task<Void, Never>?

    private var navigationFile: URL {
        directory.deletingLastPathComponent().appendingPathComponent("mac-navigation.json")
    }
    private struct NavigationCache: Codable { var schema = 1; var states: [RuntimeChatState]; var studios: [Studio] }

    private func restoreNavigationCache() {
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: navigationFile),
              let cache = try? decoder.decode(NavigationCache.self, from: data), cache.schema == 1 else { return }
        restoringNavigation = true
        studios = cache.studios
        for state in cache.states where state.summaryOnly == true { applyProjection(state, updateAttention: false) }
        // Cached revisions belong to the last connection, not the new service handshake.
        projectionRevisions.removeAll()
        restoreSelectedSession()
        restoringNavigation = false
    }

    /// The session list as it was, for the next launch to show at once. It only needs to be
    /// roughly current, so while replies stream it's saved at most every `delay` (it was every
    /// 2 seconds, encoding every session on the main thread: 12% of it during a reply), and the
    /// encoding happens off the main thread.
    private func saveNavigationSoon(after delay: Duration = .seconds(30)) {
        guard RuntimeClient.shared.supportsNavigationSummaries else { return }
        // The earliest deadline asked for wins: a quick save (the list changed) replaces a slow
        // one already waiting (a reply streaming).
        let due = ContinuousClock.now + delay
        if navigationSave != nil, let navigationSaveDue, navigationSaveDue <= due { return }
        navigationSave?.cancel()
        navigationSaveDue = due
        navigationSave = Task { [weak self] in
            try? await Task.sleep(until: due)
            guard !Task.isCancelled, let self else { return }
            self.navigationSave = nil
            self.navigationSaveDue = nil
            let cache = NavigationCache(states: self.sessions.compactMap { self.navigationStates[$0.id] }, studios: self.studios)
            let file = self.navigationFile
            _ = await Task.detached(priority: .utility) {
                let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
                guard let data = try? encoder.encode(cache) else { return }
                do {
                    try data.write(to: file, options: .atomic)
                    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
                } catch { NSLog("Chatterbox: navigation cache: \(error.localizedDescription)") }
            }.value
        }
    }

    private func restoreSelectedSession() {
        guard !selectionClearedByArchive else { return }
        guard selectedID == nil || !sessions.contains(where: { $0.id == selectedID }) else { return }
        let saved = AppPreferences.defaults.string(forKey: "macLastOpenSession").flatMap(UUID.init(uuidString:))
        let session = saved.flatMap { id in sessions.first { $0.id == id && $0.record.archivedAt == nil } }
            ?? activeSessions.first
        let home = showingHome; selectedID = session?.id; showingHome = home
        // Projects tab is retired: when the restored session is a project (Chatterbox), open Activity
        // on the left so Chatterbox sits neatly in the bottom sidebar dock instead of an orphaned Projects tab.
        if RuntimeClient.usesDaemon, !showingHome, !showingActivity, !showingHubs, !showingChatsSidebar, !showingAgentsSidebar, studioSidebarID == nil {
            showingActivity = true
        }
    }

    private func wantsTranscript(_ id: UUID) -> Bool { selectedID == id || (transcriptReaders[id] ?? 0) > 0 }

    /// Standalone windows and tiles retain their own transcripts, as well as the selected chat.
    func retainTranscript(_ session: ChatSession) {
        guard RuntimeClient.usesDaemon else { return }
        transcriptReaders[session.id, default: 0] += 1
        if RuntimeClient.shared.connected, !session.transcriptLoaded { refreshSession(session.id, immediately: true) }
    }
    func releaseTranscript(_ id: UUID) {
        guard RuntimeClient.usesDaemon else { return }
        let count = (transcriptReaders[id] ?? 0) - 1
        transcriptReaders[id] = count > 0 ? count : nil
        releaseUnseenTranscript(id)
    }
    private func releaseUnseenTranscript(_ id: UUID) {
        guard RuntimeClient.shared.supportsNavigationSummaries, !wantsTranscript(id),
              let session = sessions.first(where: { $0.id == id }), session.sentEchoes.isEmpty,
              navigationStates[id] != nil else { return }
        session.record = session.record.navigationMetadata()
        session.transcriptLoaded = false; session.transcriptStart = 0; session.transcriptTurns = []
        session.loadingInitialTranscript = false; session.loadingEarlierTranscript = false; session.transcriptProblem = nil
        // Drafts typed on this Mac stay in the session until confirmed; they are never cached.
    }

    func loadTranscript(_ session: ChatSession) { refreshSession(session.id, immediately: true) }

    /// Opening All Images or Files explicitly asks for this session's complete library.
    func prepareLibraryTranscript(_ session: ChatSession) async {
        guard RuntimeClient.usesDaemon else { return }
        if !session.transcriptLoaded {
            do {
                let state = try await RuntimeClient.shared.request("get", body: ["chatID": .string(session.id.uuidString), "limit": 40]).decode(RuntimeChatState.self)
                applyProjection(state)
            } catch { session.transcriptProblem = error.localizedDescription; return }
        }
        if session.hasEarlierTranscript {
            loadEarlierTranscript(session, complete: true)
            await historyTasks[session.id]?.value
        }
    }

    /// Earlier pages use stable message ids, even when the selected chat is streaming.
    /// - Default (`complete: false`, `oneTurn: false`, `untilTurnID: nil`): fetches one 40-item chunk.
    /// - `oneTurn: true`: fetches until at least one earlier user prompt is loaded (or start of history).
    /// - `untilTurnID` / `untilIndex`: fetches back to a specific earlier turn (up to 500 items per page).
    /// - `complete: true`: Find and Library request all pages explicitly, without a single oversized wire reply.
    func loadEarlierTranscript(
        _ session: ChatSession,
        complete: Bool = false,
        untilTurnID: UUID? = nil,
        untilIndex: Int? = nil,
        oneTurn: Bool = false,
        onFinished: (@MainActor () -> Void)? = nil
    ) {
        guard RuntimeClient.usesDaemon,
              session.hasEarlierTranscript, session.items.first != nil else {
            onFinished?()
            return
        }
        if let existing = historyTasks[session.id] {
            if complete || oneTurn || untilTurnID != nil || untilIndex != nil {
                existing.cancel()
                historyTasks[session.id] = nil
            } else {
                return
            }
        }
        let id = session.id
        let taskID = UUID()
        historyTaskTokens[id] = taskID
        session.loadingEarlierTranscript = true; session.transcriptProblem = nil
        historyTasks[id] = Task { [weak self, weak session] in
            guard let self, let session else { return }
            defer {
                if historyTaskTokens[id] == taskID {
                    historyTasks[id] = nil
                    historyTaskTokens[id] = nil
                    session.loadingEarlierTranscript = false
                }
                if !Task.isCancelled {
                    onFinished?()
                }
            }
            do {
                var foundTurnPrompt = false
                repeat {
                    guard let first = session.items.first?.id, wantsTranscript(id) else { return }
                    let limit: Int
                    if complete {
                        limit = 200
                    } else if let untilIndex {
                        let needed = max(40, session.transcriptStart - untilIndex + 4)
                        limit = min(500, needed)
                    } else {
                        limit = 40
                    }
                    let body: JSON = ["chatID": .string(id.uuidString), "before": .string(first.uuidString), "limit": .number(Double(limit))]
                    let state = try await RuntimeClient.shared.request("get", body: body, timeout: .seconds(60)).decode(RuntimeChatState.self)
                    guard !Task.isCancelled, wantsTranscript(id), session.items.first?.id == first else { return }
                    let existing = Set(session.items.map(\.id))
                    let earlier = state.record.items.filter { !existing.contains($0.id) }
                    guard !earlier.isEmpty || state.historyStart == 0 else { throw RuntimeFailure("Earlier history did not advance; try again.") }
                    if earlier.contains(where: { $0.kind == .user && $0.queued != true && $0.automatic != true }) {
                        foundTurnPrompt = true
                    }
                    session.record.items.insert(contentsOf: earlier, at: 0)
                    session.transcriptStart = state.historyStart ?? 0
                    if let turns = state.turns { session.transcriptTurns = turns }
                    let reachedTarget: Bool = {
                        if let untilTurnID, session.items.contains(where: { $0.id == untilTurnID }) { return true }
                        if let untilIndex, session.transcriptStart <= untilIndex { return true }
                        return false
                    }()
                    if reachedTarget { break }
                    if oneTurn && foundTurnPrompt { break }
                } while (complete || oneTurn || untilTurnID != nil || untilIndex != nil) && session.hasEarlierTranscript && !Task.isCancelled
                session.historyPage += 1
            } catch {
                if !Task.isCancelled { session.transcriptProblem = error.localizedDescription }
            }
        }
    }

    private func applyProjection(_ state: RuntimeChatState, updateAttention: Bool = true) {
        let id = state.record.id
        // Deleted here; the service hasn't confirmed it yet.
        if RuntimeOutbox.shared.deleting(id) { return }
        if let revision = projectionRevisions[id], state.revision < revision { return }
        if state.summaryOnly == true, projectionRevisions[id] == state.revision,
           sessions.contains(where: { $0.id == id }) {
            releaseUnseenTranscript(id)
            return
        }
        projectionRevisions[id] = state.revision
        if let summary = state.summary {
            navigationStates[id] = RuntimeChatState(record: state.record.navigationMetadata(), running: state.running,
                revision: state.revision, totalCount: state.totalCount, pendingItems: state.pendingItems,
                queuedItems: state.queuedItems, summary: summary, summaryOnly: true)
        }
        projecting = true; defer { projecting = false }
        let session: ChatSession
        var handedOverTo: UUID?
        if let existing = sessions.first(where: { $0.id == id }) {
            session = existing
            if existing.record.continuedIn == nil, selectedID == id { handedOverTo = state.record.continuedIn }
        }
        else {
            session = ChatSession(record: state.record.navigationMetadata())
            session.transcriptLoaded = false
            bindProjection(session); sessions.append(session)
        }
        session.applyingRemoteState = true
        var record = state.record
        var base = state.record; base.items = []; serviceBase[id] = base
        if state.summaryOnly == true {
            if wantsTranscript(id) || !session.sentEchoes.isEmpty {
                record.items = session.items
                record.brief = session.record.brief
                record.parentContext = session.record.parentContext
            } else {
                record.items = []
                session.transcriptLoaded = false; session.transcriptStart = 0; session.transcriptTurns = []
            }
        } else if !RuntimeClient.shared.supportsNavigationSummaries || wantsTranscript(id) {
            if let first = record.items.first?.id, let index = session.items.firstIndex(where: { $0.id == first }) {
                record.items = Array(session.items.prefix(index)) + record.items
                session.transcriptStart = min(session.transcriptStart, state.historyStart ?? 0)
            } else if session.transcriptLoaded, !session.items.isEmpty,
                      let overlap = record.items.firstIndex(where: { item in session.items.contains(where: { $0.id == item.id }) }),
                      let existingIdx = session.items.firstIndex(where: { $0.id == record.items[overlap].id }) {
                record.items = Array(session.items.prefix(existingIdx)) + Array(record.items[overlap...])
                session.transcriptStart = min(session.transcriptStart, state.historyStart ?? 0)
            } else if session.loadingEarlierTranscript, !session.items.isEmpty {
                // Keep the user's loaded slice intact while an earlier-page request is in flight.
                record.items = session.items
            } else { session.transcriptStart = state.historyStart ?? 0 }
            if let turns = state.turns { session.transcriptTurns = turns }
            session.transcriptLoaded = true
        } else { record.items = []; session.transcriptLoaded = false; session.transcriptTurns = [] }
        // Changes made here that the service hasn't confirmed stay as they are.
        if !RuntimeOutbox.shared.isEmpty { RuntimeOutbox.shared.project(&record, revision: state.revision, summary: state.summaryOnly == true) }
        session.record = record; session.isRunning = state.running
        session.listSummary = state.summary
        session.projectedPendingItems = state.pendingItems
        if let queued = state.queuedItems { session.projectedQueuedItems = queued }
        else if state.summaryOnly != true { session.projectedQueuedItems = nil }
        session.transcriptTotalCount = state.totalCount
        // Summary replies have no message acknowledgements. Never match a local sent echo
        // against itself in the transcript preserved above.
        if state.summaryOnly != true { session.keepSentEchoes() }
        if let draft = state.draft, !session.draftUnsynced { session.draft = draft.text; session.draftAttachments = draft.attachments }
        session.applyingRemoteState = false
        if let handedOverTo { followHandOver(to: handedOverTo) }
        else if followWhenListed == id { followHandOver(to: id) }
        if updateAttention { Attention.shared.update(session, model: self, updatesBadge: !restoringNavigation) }
        if !restoringNavigation { saveNavigationSoon() }
    }

    private func refreshSession(_ id: UUID, immediately: Bool = false) {
        guard RuntimeClient.usesDaemon, RuntimeClient.shared.connected else { return }
        guard refreshTasks[id] == nil else { refreshAgain.insert(id); return }
        refreshTasks[id] = Task { [weak self] in
            guard let self else { return }
            if !immediately { try? await Task.sleep(for: .milliseconds(100)) }
            repeat {
                refreshAgain.remove(id)
                let visible = wantsTranscript(id)
                let session = sessions.first { $0.id == id }
                let needsInitial = visible && session?.transcriptLoaded != true
                if needsInitial { session?.loadingInitialTranscript = true; session?.transcriptProblem = nil }
                do {
                    var body: [String: JSON] = ["chatID": .string(id.uuidString)]
                    if RuntimeClient.shared.supportsNavigationSummaries { body["limit"] = 40 }
                    if RuntimeClient.shared.supportsNavigationSummaries && !visible { body["summaryOnly"] = true }
                    let state = try await RuntimeClient.shared.request("get", body: .object(body)).decode(RuntimeChatState.self)
                    applyProjection(state)
                } catch {
                    if needsInitial { session?.transcriptProblem = error.localizedDescription }
                    Diagnostics.note(error.localizedDescription)
                }
                if needsInitial { session?.loadingInitialTranscript = false }
            } while refreshAgain.contains(id) && RuntimeClient.shared.connected
            refreshTasks[id] = nil
        }
    }
    /// Reloads the chat list from the background service. One at a time: a request during a
    /// reload runs once after it. A failed reload retries (1, 2, 4 s, then every 10 s) while
    /// connected; it used to give up, leaving the sidebar empty until something else changed.
    @ObservationIgnored private var resyncing=false
    @ObservationIgnored private var resyncAgain=false
    private func requestResync() {
        guard !resyncing else { resyncAgain=true; return }
        resyncing=true
        Task {
            var attempt=0
            repeat {
                resyncAgain=false
                while !(await resyncOnce()) {
                    guard RuntimeClient.shared.connected else { break }
                    try? await Task.sleep(for:.seconds(attempt < 3 ? Double(1 << attempt) : 10))
                    attempt += 1
                }
            } while resyncAgain && RuntimeClient.shared.connected
            resyncing=false
        }
    }
    private func resyncOnce() async -> Bool {
        let started=Date()
        do {
            // Studio names and membership are small and needed when choosing the first chat.
            let remoteStudios=try await RuntimeClient.shared.request("getStudios").decode([Studio].self)
            // Studios changed here and not confirmed yet keep this Mac's copy (RuntimeOutbox).
            if !RuntimeOutbox.shared.has(nil, op: "studios") { studios=remoteStudios }
            if let remoteHubs = try? await RuntimeClient.shared.request("getHubs").decode([Hub].self),
               !RuntimeOutbox.shared.has(nil, op: "hubs") {
                hubs = remoteHubs
            }
            if let remoteCategories = try? await RuntimeClient.shared.request("getChatCategories").decode(ChatCategoryConfig.self),
               !RuntimeOutbox.shared.has(nil, op: "chatCategories") {
                chatCategories = remoteCategories
            }
            let summaries = RuntimeClient.shared.supportsNavigationSummaries
            if !loadedSessionList {
                sessionLoadStatus = "Loading working sessions…"
                if RuntimeClient.shared.supportsPriorityList {
                    let working = try await RuntimeClient.shared.request("list", body: ["workingOnly": true, "summaryOnly": .bool(summaries)], timeout: .seconds(60)).decode([RuntimeChatState].self)
                    for state in working { applyProjection(state) }
                    Diagnostics.note("Working sessions ready in \(String(format:"%.1f",Date().timeIntervalSince(started))) s (\(working.count) sessions)")
                }
                if let selectedID { refreshSession(selectedID, immediately: true) }
                sessionLoadStatus = "Loading session summaries…"
                await Task.yield()
            }
            let states = try await RuntimeClient.shared.request("list", body: ["summaryOnly": .bool(summaries)], timeout: .seconds(60)).decode([RuntimeChatState].self)
            // A session made here that the service doesn't have yet stays (RuntimeOutbox).
            let ids = Set(states.map { $0.record.id }); sessions.removeAll { !ids.contains($0.id) && !RuntimeOutbox.shared.creating($0.id) }
            serviceBase = serviceBase.filter { ids.contains($0.key) }
            navigationStates = navigationStates.filter { ids.contains($0.key) }
            projectionRevisions = projectionRevisions.filter { ids.contains($0.key) }
            restoringNavigation = true
            for state in states { applyProjection(state) }
            restoreSelectedSession()
            restoringNavigation = false
            if let seen = try? await RuntimeClient.shared.request("getSeen").decode([String: Date].self) {
                Attention.shared.reconcileSeen(seen, in: self)
            }
            Attention.shared.refreshBadge()
            if let selectedID, let selected, !selected.transcriptLoaded { refreshSession(selectedID, immediately: true) }
            loadedSessionList = true
            sessionLoadStatus = nil
            saveNavigationSoon(after: .seconds(2))
            for session in sessions { session.resendDraftIfUnsynced() }
            await RuntimePreferenceProjection.shared.start()
            reloadPinnedThreads()
            let pins = try await RuntimeClient.shared.request("getPins").decode([Pin].self)
            if !RuntimeOutbox.shared.has(nil, op: "pins") { PinStore.shared.applyRuntimePins(pins) }
            let elapsed=Date().timeIntervalSince(started)
            if elapsed > 2 { Diagnostics.note("Session list took \(String(format:"%.1f",elapsed)) s to load from the background service (\(states.count) sessions)") }
            return true
        } catch {
            if !loadedSessionList { sessionLoadStatus = "Loading sessions failed. Retrying…" }
            Diagnostics.note("Couldn't load the session list from the background service; retrying: \(error.localizedDescription)")
            return false
        }
    }
    /// Claude's connector is signing in: Allow, on this Mac, before it can use Chatterbox.
    private func askToAllowConnector(_ id: String, client: String) {
        DispatchQueue.main.async {
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = "Allow \(client) to use Chatterbox?"
            alert.informativeText = "It will see your sessions and can send messages, start sessions, answer approvals and stop replies on this Mac, as the iPhone app can. Allow only if you just added the Chatterbox connector in Claude. You can remove it later in Settings, with your paired iPhones."
            alert.addButton(withTitle: "Allow")
            alert.addButton(withTitle: "Don't Allow")
            let allow = alert.runModal() == .alertFirstButtonReturn
            RuntimeClient.shared.command("connector", body: ["request": .string(id), "allow": .bool(allow)])
        }
    }

    private func runtimeEvent(_ event:RuntimeEvent) {
        // Hub Agents (AgentsUI.swift) follow "agents.changed", reconnects and changed sessions.
        AgentModel.shared.runtimeEvent(event)
        if event.kind=="agents.changed" {return}
        // A project's issue board (IssueBoardView.swift) follows "issues.changed".
        IssueBoardModel.shared.runtimeEvent(event)
        if event.kind=="issues.changed" {return}
        // How hard the Mac is working (MacPressureViews.swift).
        MacPressureModel.shared.runtimeEvent(event)
        if event.kind=="pressure.changed" {return}
        // The pages agents made (Doodles.swift).
        Doodles.shared.runtimeEvent(event)
        if event.kind=="doodles.changed" {return}
        // A provider's usage limit is running low (Usage.swift, in the service).
        if event.kind=="usage.warning",let title=event.payload?["title"]?.string {Attention.shared.notifyUsage(title:title,body:event.payload?["body"]?.string ?? "");return}
        if event.kind=="pin.open",let raw=event.payload,let pin=try? raw.decode(Pin.self){PinStore.shared.open(pin);return}
        if event.kind=="connector.request",let id=event.payload?["id"]?.string,let client=event.payload?["client"]?.string{askToAllowConnector(id,client:client);return}
        // Pinned or unpinned on the phone: the service sends the new list.
        if event.kind=="pins.changed",let ids=event.payload?.array {pinnedThreadIDs=ids.compactMap{$0.string.flatMap(UUID.init(uuidString:))};return}
        // Changed or run on the phone: the Automations screens read them again.
        if event.kind=="automations.changed" {automationsChanged();return}
        // Viewed on the phone (or another window): clear any unread "New reply" state here.
        if event.kind=="chat.seen", let id = event.payload?["chatID"]?.string.flatMap(UUID.init(uuidString:)) {
            let at: Date = if case .number(let seconds) = event.payload?["at"] { Date(timeIntervalSince1970: seconds) } else { Date() }
            Attention.shared.markSeen(id, syncToRuntime: false, at: at)
            return
        }
        if event.kind == "runtime.resync" {
            projectionRevisions.removeAll()
            // Connected again: changes the service hasn't confirmed go now, before the list.
            RuntimeOutbox.shared.reconnected()
        }
        if event.kind == "turn.finished", event.payload?["silent"]?.bool == true,
           let id = event.chatID, let session = sessions.first(where: { $0.id == id }) {
            session.skipFinishedAlert = true
        }
        if event.kind=="runtime.resync" || event.kind=="runtime.configuration" || event.kind=="chat.created" || event.kind=="chat.deleted" {
            requestResync()
        } else if let id = event.chatID {
            refreshSession(id)
        }
    }

}

/// Text and attachments to add to a session's message box, for the open chat view to take in
/// (or the next one to open for that session).
struct ComposerInsertion: Equatable {
    var id = UUID()
    var session: UUID
    var text: String
    var attachments: [Attachment]
}

extension AppModel {
    /// The project session feedback goes to: Settings' choice, else the project in a folder
    /// named Chatterbox (one session per project, so it's that one).
    var feedbackProject: ChatSession? {
        let chosen = AppPreferences.defaults.string(forKey: "feedbackProjectFolder").map(RuntimePaths.normalize)
        let projects = sidebarProjects.filter { $0.record.projectFolder != nil && $0.record.worktreeOf == nil }
        if let chosen, let match = projects.first(where: { $0.record.projectFolder.map(RuntimePaths.normalize) == chosen }) { return match }
        return projects.first { URL(fileURLWithPath: $0.record.projectFolder ?? "").lastPathComponent == "Chatterbox" }
    }

    /// Feedback, step 1: a picture of `window` (toolbar and all), opened for annotating.
    func startFeedback(from window: NSWindow?) {
        guard let window, let frame = window.contentView?.superview ?? window.contentView,
              let bitmap = frame.bitmapImageRepForCachingDisplay(in: frame.bounds) else { return }
        frame.cacheDisplay(in: frame.bounds, to: bitmap)
        guard let png = bitmap.representation(using: .png, properties: [:]) else { return }
        let stamp = DateFormatter()
        stamp.dateFormat = "yyyy-MM-dd HH.mm"
        feedbackShot = try? Attachments.importImageData(png, name: "Chatterbox feedback " + stamp.string(from: Date()))
    }

    /// Feedback, step 2: the annotated screenshot and notes wait in the Chatterbox session's
    /// message box, which opens, for you to finish typing and send.
    func placeFeedback(text: String, attachments: [Attachment]) {
        guard let project = feedbackProject else {
            let alert = NSAlert()
            alert.messageText = "No Chatterbox project"
            alert.informativeText = "Feedback goes to the project session for Chatterbox's folder. Open that folder as a project, or choose one in Settings."
            alert.runModal()
            return
        }
        showingHome = false; showingHubs = false; showingActivity = false; showingSettings = false; showingCommandCenter = false; showingAutomations = false
        selectedID = project.id
        composerInsertion = ComposerInsertion(session: project.id, text: text, attachments: attachments)
    }
}

