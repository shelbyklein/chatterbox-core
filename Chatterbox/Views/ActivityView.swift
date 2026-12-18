import AppKit
import Observation
import SwiftUI

/// Mac-local Activity visibility, separate from read state and saved conversations
/// (mirrors MobileActivityDismissals on iOS). Dismissing hides an item from the Activity tab
/// until a new turn starts or a newer reply arrives.
@MainActor
@Observable
final class MacActivityDismissals {
    static let shared = MacActivityDismissals()
    private let key = "macActivityDismissals"

    private struct Record: Codable {
        var through: Date?
        var runningKey: String?
        var queuedCount: Int?
        var savedAt: Date
    }

    private var records: [String: Record]

    private init() {
        records = AppPreferences.defaults.data(forKey: key)
            .flatMap { try? JSONDecoder().decode([String: Record].self, from: $0) } ?? [:]
    }

    func hidesReply(for session: ChatSession) -> Bool {
        let latest = session.record.turnCompletions?.last?.endedAt ?? session.record.updatedAt
        return latest <= (records[session.id.uuidString]?.through ?? .distantPast)
    }

    func hidesWorking(_ session: ChatSession) -> Bool {
        records[session.id.uuidString]?.runningKey == Self.runningKey(for: session)
    }

    func hidesQueued(_ session: ChatSession) -> Bool {
        guard let saved = records[session.id.uuidString]?.queuedCount else { return false }
        return saved == session.queuedItems.count
    }

    func dismissWorking(_ session: ChatSession) {
        update(session.id) { $0.runningKey = Self.runningKey(for: session) }
    }

    func dismissReply(_ session: ChatSession) {
        let latest = session.record.turnCompletions?.last?.endedAt ?? session.record.updatedAt
        update(session.id) { $0.through = max($0.through ?? .distantPast, latest) }
    }

    func dismissQueued(_ session: ChatSession) {
        update(session.id) { $0.queuedCount = session.queuedItems.count }
    }

    func reconcile(_ sessions: [ChatSession]) {
        guard !records.isEmpty else { return }
        let byID = Dictionary(uniqueKeysWithValues: sessions.map { ($0.id.uuidString, $0) })
        var changed = false
        for id in Array(records.keys) {
            guard let session = byID[id], session.record.archivedAt == nil else { continue }
            if !session.isRunning && !session.hasBackgroundWork && records[id]?.runningKey != nil {
                records[id]?.runningKey = nil
                changed = true
            }
            if session.queuedItems.isEmpty && records[id]?.queuedCount != nil {
                records[id]?.queuedCount = nil
                changed = true
            }
        }
        if changed { save() }
    }

    func reconcile(_ session: ChatSession) {
        guard !records.isEmpty, session.record.archivedAt == nil else { return }
        let id = session.id.uuidString
        guard records[id] != nil else { return }
        var changed = false
        if !session.isRunning && !session.hasBackgroundWork && records[id]?.runningKey != nil {
            records[id]?.runningKey = nil
            changed = true
        }
        if session.queuedItems.isEmpty && records[id]?.queuedCount != nil {
            records[id]?.queuedCount = nil
            changed = true
        }
        if changed { save() }
    }

    private func update(_ id: UUID, mutate: (inout Record) -> Void) {
        let key = id.uuidString
        var record = records[key] ?? Record(savedAt: Date())
        mutate(&record)
        record.savedAt = Date()
        records[key] = record
        save()
    }

    private static func runningKey(for session: ChatSession) -> String {
        if let lastCompletion = session.record.turnCompletions?.last {
            return "after:\(lastCompletion.endedAt.timeIntervalSince1970)"
        }
        return "running:\(session.items.count)"
    }

    private func save() {
        let cutoff = Date().addingTimeInterval(-30 * 86400)
        records = records.filter { $0.value.savedAt > cutoff }
        if let data = try? JSONEncoder().encode(records) {
            AppPreferences.defaults.set(data, forKey: key)
        }
    }
}

/// Activity sidebar for the desktop split layout: shows session cards (or list rows) on the left
/// grouped by Working (waiting-on-you pushed to the top), New Replies, Queued, and Recent, while
/// the open session stays visible on the right.
struct ActivitySidebar: View {
    @Environment(AppModel.self) private var model
    @AppStorage("sidebarRowSpacing") private var sidebarRowSpacing = 0.0
    /// The Agents grid's width, which sets its columns and circle size.
    @State private var agentsWidth: CGFloat = 0
    let search: String
    let cards: Bool
    /// Under the Agents sidebar's cards (Shelby, 2026-12-09): no scroll view or Agents of its
    /// own; what's active (Needs you, Working), New replies, then Pinned threads.
    var underAgents = false
    /// When true, omits Chatterbox (and its sidechats/work threads) because Chatterbox is already
    /// persistently docked at the bottom of the left sidebar.
    var hideDockedChatterbox = false
    let menu: (ChatSession) -> AnyView

    @AppStorage("macActivitySidebarCards") private var activityCardsPref = true
    @AppStorage("macActivityRecentCards") private var recentCards = true
    @Environment(\.readerStyle) private var readerStyle

    private var desk: DeskModel { .shared }
    private var dismissals: MacActivityDismissals { MacActivityDismissals.shared }
    private var machineFilter: MacMachineFilter { .shared }
    private var trimmedSearch: String { search.trimmingCharacters(in: .whitespacesAndNewlines) }

    private struct ActivityAgentItem: Identifiable {
        let id: UUID
        let sessionID: UUID
        let name: String
        let scopeLabel: String
        let agent: Companion.DeskAgent?
        let session: ChatSession?
    }

    private var agentItems: [ActivityAgentItem] {
        let needle = trimmedSearch
        var items: [ActivityAgentItem] = []
        var seenSessions = Set<UUID>()

        for agent in desk.agents {
            let session = model.session(id: agent.sessionID)
            if !needle.isEmpty {
                let haystack = [agent.name, agent.scopeLabel, agent.lastSummary ?? "", session?.title ?? ""]
                guard haystack.contains(where: { $0.localizedCaseInsensitiveContains(needle) }) else { continue }
            }
            seenSessions.insert(agent.sessionID)
            items.append(ActivityAgentItem(
                id: agent.id,
                sessionID: agent.sessionID,
                name: agent.name,
                scopeLabel: agent.scopeLabel,
                agent: agent,
                session: session
            ))
        }

        for session in model.sidebarAgents where !seenSessions.contains(session.id) {
            if !needle.isEmpty {
                guard matchesSearch(session) else { continue }
            }
            seenSessions.insert(session.id)
            items.append(ActivityAgentItem(
                id: session.record.agentID ?? session.id,
                sessionID: session.id,
                name: session.title,
                scopeLabel: model.studio(for: session)?.name ?? session.projectName,
                agent: nil,
                session: session
            ))
        }

        return items
    }

    private func isAgentSession(_ session: ChatSession, agentSessionIDs: Set<UUID>) -> Bool {
        agentSessionIDs.contains(session.id) || session.record.agentID != nil
    }

    // MARK: - Buckets

    private struct Entry: Identifiable {
        enum Kind {
            case workNeedsYou(front: ChatSession?)
            case needsYou
            case working
            case newReply
            case queued
            case recent
            case pinned
        }

        let session: ChatSession
        let kind: Kind
        let quests: [ChatSession]
        var id: String { "\(tag)-\(session.id.uuidString)" }
        private var tag: String {
            switch kind {
            case .workNeedsYou: "work"
            case .needsYou: "needs"
            case .working: "working"
            case .newReply: "reply"
            case .queued: "queued"
            case .recent: "recent"
            case .pinned: "pinned"
            }
        }
    }

    private func matchesSearch(_ session: ChatSession) -> Bool {
        let needle = trimmedSearch
        guard !needle.isEmpty else { return true }
        let studioName = model.studio(for: session)?.name ?? ""
        let reply = StudioSessionSummary.note(session, limit: 160)
        let haystack = [session.title, session.projectName, studioName, session.record.worktreeBranch ?? "", reply] + session.tags
        return haystack.contains { $0.localizedCaseInsensitiveContains(needle) }
    }

    private func familyRootID(of session: ChatSession) -> UUID {
        model.nestingRoot(of: session)?.id ?? session.id
    }

    private enum DisplayEntry: Identifiable {
        case local(Entry)
        case peer(ThreadListing, String)

        var id: String {
            switch self {
            case .local(let entry): entry.id
            case .peer(let row, let section): "\(section)-peer-\(row.computer)-\(row.chat.uuidString)"
            }
        }

        @MainActor var sortDate: Date {
            switch self {
            case .local(let entry): entry.session.record.updatedAt
            case .peer(let row, _): row.date
            }
        }

        @MainActor var isWaiting: Bool {
            switch self {
            case .local(let entry): entry.session.isWaitingOnYou
            case .peer(let row, _): row.waiting
            }
        }
    }

    private func matchesPeerSearch(_ row: ThreadListing) -> Bool {
        let needle = trimmedSearch
        guard !needle.isEmpty else { return true }
        let haystack = [row.title, row.backend, row.label] + (row.tags ?? [])
        return haystack.contains { $0.localizedCaseInsensitiveContains(needle) }
    }

    private struct Buckets {
        let working: [DisplayEntry]
        let replies: [Entry]
        let queued: [Entry]
        let pinned: [Entry]
        let recent: [DisplayEntry]
        var activeCount: Int { working.count + replies.count + queued.count }
    }

    /// Computes all Activity buckets in a single pass per render using O(1) docked/agent ID sets
    /// and cheap running/queued checks first, avoiding repeated scans or `record` copies across 1,000+ sessions.
    private func computeBuckets(includeRecent: Bool) -> Buckets {
        let showLocal = machineFilter.showsLocal
        let showPeer = machineFilter.showsPeer
        let dockedIDs = hideDockedChatterbox ? model.chatterboxFamilyIDs : []
        let agentSessionIDs = Set(desk.agents.map(\.sessionID))

        let localWorking: [Entry]
        let replies: [Entry]
        let queued: [Entry]
        let pinned: [Entry]
        let localRecent: [Entry]

        if showLocal {
            let workingRaw = model.activeSessions.filter { session in
                guard session.isWaitingOnYou || session.isRunning || session.hasBackgroundWork else { return false }
                guard !dockedIDs.contains(session.id), !isAgentSession(session, agentSessionIDs: agentSessionIDs) else { return false }
                return !dismissals.hidesWorking(session) && matchesSearch(session)
            }
            .sorted { a, b in
                if a.isWaitingOnYou != b.isWaitingOnYou { return a.isWaitingOnYou }
                return a.record.updatedAt > b.record.updatedAt
            }
            localWorking = groupFamilies(workingRaw, kind: .working)
            let workingRoots = Set(localWorking.map(\.session.id))

            let repliesRaw = Attention.shared.finishedChats(in: model).filter { session in
                guard !dockedIDs.contains(session.id), !isAgentSession(session, agentSessionIDs: agentSessionIDs) else { return false }
                return !workingRoots.contains(familyRootID(of: session)) && !dismissals.hidesReply(for: session) && matchesSearch(session)
            }
            replies = groupFamilies(repliesRaw, kind: .newReply)
            let workingAndReplyRoots = workingRoots.union(replies.map(\.session.id))

            if underAgents {
                queued = []
            } else {
                let queuedRaw = model.activeSessions.filter { session in
                    guard !session.queuedItems.isEmpty && !session.isRunning && !session.isWaitingOnYou else { return false }
                    guard !dockedIDs.contains(session.id), !isAgentSession(session, agentSessionIDs: agentSessionIDs) else { return false }
                    return !workingAndReplyRoots.contains(familyRootID(of: session)) && !dismissals.hidesQueued(session) && matchesSearch(session)
                }
                .sorted { $0.record.updatedAt > $1.record.updatedAt }
                queued = groupFamilies(queuedRaw, kind: .queued)
            }

            let active = localWorking + replies + queued
            let activeShownIDs = Set(active.flatMap { [$0.session.id] + $0.quests.map(\.id) })
            pinned = model.pinnedThreads
                .filter { !dockedIDs.contains($0.id) && !isAgentSession($0, agentSessionIDs: agentSessionIDs) && !activeShownIDs.contains($0.id) && matchesSearch($0) }
                .map { Entry(session: $0, kind: .pinned, quests: []) }

            if includeRecent {
                let shownRoots = Set((active + pinned).map(\.session.id))
                localRecent = Attention.shared.recentChats(in: model, hours: 12)
                    .filter { !dockedIDs.contains($0.id) && !shownRoots.contains($0.id) && !model.showsInsideParentCard($0) && !isAgentSession($0, agentSessionIDs: agentSessionIDs) && matchesSearch($0) }
                    .prefix(12)
                    .map { Entry(session: $0, kind: .recent, quests: []) }
            } else {
                localRecent = []
            }
        } else {
            localWorking = []
            replies = []
            queued = []
            pinned = []
            localRecent = []
        }

        let matchingPeers: [ThreadListing] = showPeer
            ? StudioClient.shared.directory.filter { $0.agentID == nil && matchesPeerSearch($0) }
            : []
        let peerWorking = matchingPeers
            .filter { $0.running || $0.waiting }
            .map { DisplayEntry.peer($0, "working") }
        let working = (localWorking.map(DisplayEntry.local) + peerWorking).sorted { a, b in
            if a.isWaiting != b.isWaiting { return a.isWaiting }
            return a.sortDate > b.sortDate
        }

        let recent: [DisplayEntry]
        if includeRecent {
            let cutoff = Date().addingTimeInterval(-12 * 3600)
            let idlePeers = matchingPeers.filter { !$0.running && !$0.waiting }
            let recentPeers = idlePeers.filter { $0.date >= cutoff }
            let chosenPeers = (!recentPeers.isEmpty || showLocal) ? recentPeers : Array(idlePeers.prefix(12))
            recent = Array((localRecent.map(DisplayEntry.local) + chosenPeers.map { DisplayEntry.peer($0, "recent") })
                .sorted { $0.sortDate > $1.sortDate }
                .prefix(12))
        } else {
            recent = []
        }

        return Buckets(working: working, replies: replies, queued: queued, pinned: pinned, recent: recent)
    }

    /// Groups worktrees, work threads, sidequests, and Sidechats under their parent session
    /// when the parent is active, matching desktop Projects/Chats cards and iOS Activity.
    private func groupFamilies(_ list: [ChatSession], kind: Entry.Kind) -> [Entry] {
        var children: [UUID: [ChatSession]] = [:]
        for session in list {
            if let p = model.nestingRoot(of: session) { children[p.id, default: []].append(session) }
        }
        var entries: [Entry] = []
        var seen = Set<UUID>()
        for session in list {
            let head = model.nestingRoot(of: session) ?? session
            guard seen.insert(head.id).inserted else { continue }
            entries.append(Entry(session: head, kind: kind, quests: children[head.id] ?? []))
        }
        return entries
    }

    /// The Agents sidebar's part: what's active and new, then pinned threads.
    @ViewBuilder var underAgentsSections: some View {
        let buckets = computeBuckets(includeRecent: false)
        let working = buckets.working, replies = buckets.replies, pinned = buckets.pinned
        if !working.isEmpty {
            displaySectionView(title: "Working", count: working.count, spinning: true,
                               cardsOverride: $activityCardsPref, items: working)
        }
        if !replies.isEmpty {
            sectionView(title: "New replies", count: replies.count, dotColor: .blue,
                        trailingAction: ("Mark read", { markAllRead(replies) }),
                        cardsOverride: working.isEmpty ? $activityCardsPref : nil, entries: replies)
        }
        if working.isEmpty && replies.isEmpty {
            HStack(spacing: 7) {
                Image(systemName: "checkmark.circle.fill").font(.caption).foregroundStyle(.green)
                Text(trimmedSearch.isEmpty ? "All caught up" : "No active matches")
                    .font(.caption.weight(.medium)).foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 4)
        }
        if !pinned.isEmpty {
            sectionView(title: "Pinned", count: pinned.count, icon: "pin.fill", iconColor: .orange,
                        cardsOverride: (working.isEmpty && replies.isEmpty) ? $activityCardsPref : nil, entries: pinned)
        }
    }

    var body: some View {
        if underAgents {
            LazyVStack(alignment: .leading, spacing: 14) { underAgentsSections }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("agents-sidebar-activity")
                .onAppear {
                    dismissals.reconcile(model.sessions)
                }
        } else {
            fullBody
        }
    }

    private var fullBody: some View {
        let agents = agentItems
        let buckets = computeBuckets(includeRecent: true)
        let working = buckets.working
        let replies = buckets.replies
        let queued = buckets.queued
        let pinned = buckets.pinned
        let recent = buckets.recent
        let activeCount = buckets.activeCount
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                if !agents.isEmpty {
                    agentsSection(agents)
                    if activeCount > 0 || !pinned.isEmpty || !recent.isEmpty {
                        Divider().opacity(0.45).padding(.vertical, 2)
                    }
                }

                if activeCount == 0 && pinned.isEmpty && recent.isEmpty {
                    if agents.isEmpty {
                        VStack(spacing: 8) {
                            Image(systemName: trimmedSearch.isEmpty ? "checkmark.circle" : "magnifyingglass")
                                .font(.title2)
                                .foregroundStyle(.secondary)
                            Text(trimmedSearch.isEmpty ? "All caught up" : "No matching activity")
                                .font(.subheadline.weight(.semibold))
                            Text(trimmedSearch.isEmpty
                                 ? "Working sessions and new replies appear here."
                                 : "Try another name, project, or tag.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 36)
                        .padding(.horizontal, 12)
                        .accessibilityIdentifier("activity-empty")
                    } else {
                        HStack(spacing: 7) {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.green)
                            Text(trimmedSearch.isEmpty ? "All caught up" : "No other matches")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 4)
                        .padding(.top, 2)
                    }
                } else {
                    if activeCount == 0 {
                        HStack(spacing: 7) {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.green)
                            Text(trimmedSearch.isEmpty ? "All caught up" : "No active matches")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                            Spacer(minLength: 0)
                            DesktopOverviewControls(compact: true)
                        }
                        .padding(.horizontal, 8)
                        .padding(.top, 2)
                    }

                    if !working.isEmpty {
                        displaySectionView(
                            title: "Working",
                            count: working.count,
                            spinning: true,
                            showLayoutToggle: true,
                            items: working
                        )
                    }

                    if !replies.isEmpty {
                        sectionView(
                            title: "New replies",
                            count: replies.count,
                            dotColor: .blue,
                            trailingAction: ("Mark read", { markAllRead(replies) }),
                            showLayoutToggle: working.isEmpty,
                            entries: replies
                        )
                    }

                    if !queued.isEmpty {
                        sectionView(
                            title: "Queued",
                            count: queued.count,
                            icon: "clock",
                            iconColor: readerStyle.queuedColor,
                            showLayoutToggle: working.isEmpty && replies.isEmpty,
                            entries: queued
                        )
                    }

                    if !pinned.isEmpty {
                        if activeCount > 0 {
                            Divider().opacity(0.45).padding(.vertical, 2)
                        }
                        sectionView(
                            title: "Pinned",
                            count: pinned.count,
                            icon: "pin.fill",
                            iconColor: .orange,
                            entries: pinned
                        )
                    }

                    if !recent.isEmpty {
                        if activeCount > 0 || !pinned.isEmpty {
                            Divider().opacity(0.45).padding(.vertical, 2)
                        }
                        displaySectionView(
                            title: "Recent",
                            count: recent.count,
                            dotColor: .secondary.opacity(0.45),
                            cardsOverride: $recentCards,
                            items: recent
                        )
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
        }
        .accessibilityLabel("Activity")
        .accessibilityIdentifier("mac-activity-sidebar")
        .onAppear {
            desk.appeared()
            dismissals.reconcile(model.sessions)
        }
        .onDisappear { desk.disappeared() }
    }

    // MARK: - Agents section

    /// Columns for the Agents grid at this width (Shelby, 2026-12-09): like a wrapping flexbox,
    /// as many ~64pt circles as fit, 3 at the narrowest up to 5 at the widest; each circle then
    /// grows to fill its column. Items start top-left.
    nonisolated static func agentGrid(width: CGFloat, spacing: CGFloat = 10) -> (columns: Int, cell: CGFloat) {
        guard width > 0 else { return (3, 59) }
        let fit = Int((width + spacing) / (64 + spacing))
        let columns = min(5, max(3, fit))
        return (columns, (width - spacing * CGFloat(columns - 1)) / CGFloat(columns))
    }

    private func agentsSection(_ items: [ActivityAgentItem]) -> some View {
        // A couple of points short of the edge, so the selection ring isn't clipped.
        let grid = Self.agentGrid(width: max(0, agentsWidth - 3))
        let columns = Array(repeating: GridItem(.fixed(grid.cell), spacing: 10, alignment: .topLeading), count: grid.columns)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Text("Agents")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityAddTraits(.isHeader)
                Text("\(items.count)")
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.tertiary)
                Spacer(minLength: 4)
            }
            .padding(.horizontal, 4)

            LazyVGrid(columns: columns, alignment: .leading, spacing: 12) {
                ForEach(items) { item in
                    agentCircle(item, size: grid.cell)
                }
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { agentsWidth = $0 }
            .padding(.horizontal, 4)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("activity-agents-section")
    }

    private func agentCircle(_ item: ActivityAgentItem, size: CGFloat) -> some View {
        AgentCircleView(item: item, size: size, open: open, menu: menu)
    }

    // MARK: - Section rendering

    @ViewBuilder
    private func sectionView(
        title: String,
        count: Int,
        dotColor: Color? = nil,
        spinning: Bool = false,
        icon: String? = nil,
        iconColor: Color = .secondary,
        trailingAction: (String, () -> Void)? = nil,
        showLayoutToggle: Bool = false,
        cardsOverride: Binding<Bool>? = nil,
        entries: [Entry]
    ) -> some View {
        displaySectionView(
            title: title,
            count: count,
            dotColor: dotColor,
            spinning: spinning,
            icon: icon,
            iconColor: iconColor,
            trailingAction: trailingAction,
            showLayoutToggle: showLayoutToggle,
            cardsOverride: cardsOverride,
            items: entries.map(DisplayEntry.local)
        )
    }

    @ViewBuilder
    private func displaySectionView(
        title: String,
        count: Int,
        dotColor: Color? = nil,
        spinning: Bool = false,
        icon: String? = nil,
        iconColor: Color = .secondary,
        trailingAction: (String, () -> Void)? = nil,
        showLayoutToggle: Bool = false,
        cardsOverride: Binding<Bool>? = nil,
        items: [DisplayEntry]
    ) -> some View {
        let usesCards = cardsOverride?.wrappedValue ?? cards
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                if spinning {
                    ActivitySpinner(color: .secondary)
                        .frame(width: 10, height: 10)
                } else if let icon {
                    Image(systemName: icon)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(iconColor)
                } else if let dotColor {
                    Circle().fill(dotColor).frame(width: 6, height: 6)
                }
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityAddTraits(.isHeader)
                Text("\(count)")
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.tertiary)
                Spacer(minLength: 4)
                if let trailingAction {
                    Button(trailingAction.0, action: trailingAction.1)
                        .buttonStyle(.plain)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.blue)
                        .help("Mark every unseen reply as read")
                }
                if let cardsOverride {
                    ListCardsToggle(cards: cardsOverride, compact: true)
                        .help("List or cards for \(title)")
                } else if showLayoutToggle {
                    DesktopOverviewControls(compact: true)
                }
            }
            .padding(.horizontal, 8)

            if usesCards {
                CardRows(items: items) { item in
                    switch item {
                    case .local(let entry): cardItem(entry)
                    case .peer(let row, _): PeerChatCell(row: row, card: true)
                    }
                }
            } else {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(items) { item in
                        switch item {
                        case .local(let entry): rowItem(entry)
                        case .peer(let row, _): PeerChatCell(row: row, card: false)
                        }
                    }
                }
            }
        }
    }

    private func cardItem(_ entry: Entry) -> some View {
        CardItemView(entry: entry, open: open) {
            AnyView(entryMenu(entry))
        }
    }

    private func rowItem(_ entry: Entry) -> some View {
        RowItemView(
            entry: entry,
            sidebarRowSpacing: sidebarRowSpacing,
            open: open,
            entryMenu: { AnyView(entryMenu(entry)) },
            menu: menu
        )
    }

    // MARK: - Leaf selection views (isolate model.selectedID from bucket recomputation)

    private struct AgentCircleView: View {
        @Environment(AppModel.self) private var model
        @Environment(\.readerStyle) private var readerStyle
        let item: ActivityAgentItem
        let size: CGFloat
        let open: (ChatSession) -> Void
        let menu: (ChatSession) -> AnyView

        private var desk: DeskModel { .shared }

        var body: some View {
            // The picture fills the cell inside its model ring (3.5pt gap each side).
            let avatar = max(32, size - 8)
            let session = item.session
            let selected = model.selectedID == item.sessionID
            let modelColor = session.map { readerStyle.color(for: $0) } ?? Color.accentColor
            let running = session?.isRunning == true || (item.agent.map { $0.isRunning == true || desk.runningAgents.contains($0.id) } ?? false)
            let waiting = session?.isWaitingOnYou == true
            let unread = Attention.shared.unread.contains(item.sessionID)
            let hasQueued = !(session?.queuedItems.isEmpty ?? true)
            let modelLabel = session?.record.provider.label ?? session?.record.backend.label ?? ""
            let helpParts = [
                item.name,
                (!item.scopeLabel.isEmpty && item.scopeLabel.caseInsensitiveCompare(item.name) != .orderedSame) ? item.scopeLabel : nil,
                modelLabel.isEmpty ? nil : modelLabel
            ].compactMap { $0 }

            Button {
                if let session {
                    open(session)
                } else {
                    Task { await desk.openWhenListed(item.sessionID, in: model) }
                }
            } label: {
                ZStack(alignment: .bottomTrailing) {
                    ZStack {
                        if let agent = item.agent {
                            DeskAgentAvatar(agent: agent, size: avatar)
                        } else {
                            Circle()
                                .fill(modelColor.opacity(0.16))
                                .frame(width: avatar, height: avatar)
                                .overlay {
                                    Image(systemName: "person.fill")
                                        .font(.system(size: avatar * 0.42, weight: .semibold))
                                        .foregroundStyle(modelColor)
                                }
                        }
                    }
                    .padding(3.5)
                    .background(
                        Circle()
                            .fill(selected ? modelColor.opacity(0.16) : Color.clear)
                    )
                    .overlay(
                        Circle()
                            .strokeBorder(modelColor.opacity(selected ? 1.0 : 0.85), lineWidth: selected ? 3 : 2.25)
                    )
                    .contentShape(Circle())

                    if waiting {
                        Circle()
                            .fill(Color.attention)
                            .frame(width: 15, height: 15)
                            .overlay {
                                Image(systemName: "exclamationmark")
                                    .font(.system(size: 8.5, weight: .bold))
                                    .foregroundStyle(.white)
                            }
                            .overlay(Circle().stroke(Color(nsColor: .windowBackgroundColor), lineWidth: 2))
                    } else if running {
                        Circle()
                            .fill(Color(nsColor: .controlBackgroundColor))
                            .frame(width: 16, height: 16)
                            .overlay {
                                ActivitySpinner(color: modelColor)
                                    .frame(width: 10, height: 10)
                            }
                            .overlay(Circle().stroke(Color(nsColor: .windowBackgroundColor), lineWidth: 1.5))
                    } else if unread {
                        Circle()
                            .fill(Color.blue)
                            .frame(width: 11, height: 11)
                            .overlay(Circle().stroke(Color(nsColor: .windowBackgroundColor), lineWidth: 2))
                    } else if hasQueued {
                        Circle()
                            .fill(readerStyle.queuedColor)
                            .frame(width: 11, height: 11)
                            .overlay(Circle().stroke(Color(nsColor: .windowBackgroundColor), lineWidth: 2))
                    }
                }
            }
            .buttonStyle(.plain)
            .help(helpParts.joined(separator: " \u{00B7} "))
            .accessibilityLabel(helpParts.joined(separator: ", "))
            .accessibilityIdentifier("activity-agent-\(item.id.uuidString)")
            .contextMenu {
                if unread {
                    Button { Attention.shared.markSeen(item.sessionID) } label: {
                        Label("Mark as Read", systemImage: "checkmark.circle")
                    }
                }
                if let agent = item.agent {
                    Button("Check Now") { Task { await desk.runAgent(agent.id) } }
                        .disabled(running)
                }
                if let session {
                    if unread || item.agent != nil { Divider() }
                    menu(session)
                }
            }
        }
    }

    private struct CardItemView: View {
        @Environment(AppModel.self) private var model
        let entry: Entry
        let open: (ChatSession) -> Void
        let entryMenu: () -> AnyView

        var body: some View {
            let deskStatus = Companion.DeskCardStatus.status(
                for: entry.session.id,
                in: DeskModel.shared.snapshot,
                isRunning: entry.session.isRunning
            )
            ThreadCard(
                session: entry.session,
                expanded: false,
                iconOnly: false,
                selected: model.selectedID == entry.session.id,
                showsThumbnail: false,
                showOrigin: false,
                showHubOriginBelowTitle: true,
                deskStatus: deskStatus
            ) {
                open(entry.session)
            }
            .contextMenu { entryMenu() }
        }
    }

    private struct RowItemView: View {
        @Environment(AppModel.self) private var model
        let entry: Entry
        let sidebarRowSpacing: Double
        let open: (ChatSession) -> Void
        let entryMenu: () -> AnyView
        let menu: (ChatSession) -> AnyView

        var body: some View {
            let selected = model.selectedID == entry.session.id
            let children = model.childChats(of: entry.session)
            let waiting = entry.session.isWaitingOnYou || children.contains(where: \.isWaitingOnYou)
            VStack(alignment: .leading, spacing: 2) {
                SidebarRow(session: entry.session, shortcut: nil, showOrigin: true)
                    .padding(.horizontal, 8)
                    .padding(.vertical, sidebarRowSpacing / 2 + 4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 8)
                            .fill(selected ? SessionMarks.selectedFill : Color.clear)
                            .needsYouBar(waiting)
                    )
                    .contentShape(Rectangle())
                    .onTapGesture { open(entry.session) }
                    .contextMenu { entryMenu() }
                ForEach(children) { child in
                    let childSelected = model.selectedID == child.id
                    SidebarRow(session: child, shortcut: nil, compact: true)
                        .padding(.vertical, 3)
                        .padding(.leading, 26)
                        .padding(.trailing, 8)
                        .overlay(alignment: .leading) {
                            Image(systemName: child.record.worktreeOf != nil ? "arrow.triangle.branch"
                                  : child.record.workOf != nil ? "arrow.turn.down.right"
                                  : child.isSidequest ? "point.topleft.down.to.point.bottomright.curvepath"
                                  : "bubble.left.and.bubble.right")
                                .font(.system(size: 9, weight: .semibold)).foregroundStyle(.tertiary)
                                .padding(.leading, 10)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: 7)
                                .fill(childSelected ? SessionMarks.selectedFill : Color.clear)
                                .needsYouBar(child.isWaitingOnYou)
                        )
                        .contentShape(Rectangle())
                        .onTapGesture { open(child) }
                        .contextMenu { menu(child) }
                }
            }
        }
    }

    // MARK: - Actions

    @ViewBuilder
    private func entryMenu(_ entry: Entry) -> some View {
        if canMarkRead(entry) {
            Button { markRead(entry) } label: {
                Label("Mark as Read", systemImage: "checkmark.circle")
            }
        }
        if canDismiss(entry) {
            Button { dismiss(entry) } label: {
                Label("Dismiss from Activity", systemImage: "eye.slash")
            }
        }
        if canMarkRead(entry) || canDismiss(entry) {
            Divider()
        }
        menu(entry.session)
    }

    private func open(_ session: ChatSession) {
        model.selectedID = session.id
        Attention.shared.markSeen(session.id)
    }

    private func canMarkRead(_ entry: Entry) -> Bool {
        if case .newReply = entry.kind { return true }
        return Attention.shared.unread.contains(entry.session.id)
            || entry.quests.contains { Attention.shared.unread.contains($0.id) }
    }

    private func canDismiss(_ entry: Entry) -> Bool {
        switch entry.kind {
        case .recent, .workNeedsYou, .pinned: return false
        case .needsYou, .working, .newReply, .queued: return true
        }
    }

    private func markRead(_ entry: Entry) {
        Attention.shared.markSeen(entry.session.id)
        for quest in entry.quests {
            Attention.shared.markSeen(quest.id)
        }
    }

    private func markAllRead(_ replies: [Entry]) {
        for entry in replies {
            markRead(entry)
        }
    }

    private func dismiss(_ entry: Entry) {
        switch entry.kind {
        case .working, .needsYou:
            dismissals.dismissWorking(entry.session)
            for quest in entry.quests { dismissals.dismissWorking(quest) }
        case .newReply:
            dismissals.dismissReply(entry.session)
            for quest in entry.quests { dismissals.dismissReply(quest) }
        case .queued:
            dismissals.dismissQueued(entry.session)
            for quest in entry.quests { dismissals.dismissQueued(quest) }
        case .recent, .workNeedsYou, .pinned:
            break
        }
    }
}
