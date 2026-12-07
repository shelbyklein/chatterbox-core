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

/// Full-window card-based Activity view on Mac, mirroring the iOS Activity tab:
/// Needs You, Working, New Replies, Queued, and Recent sessions.
struct ActivityView: View {
    enum Filter: String, CaseIterable, Identifiable {
        case all = "All"
        case working = "Working"
        case replies = "New Replies"
        case needsYou = "Needs You"
        var id: Self { self }
    }

    @Environment(AppModel.self) private var model
    @AppStorage("macActivityCards") private var showsCards = true
    @State private var filter: Filter = .all
    @State private var search = ""
    let menu: (ChatSession) -> AnyView

    private var dismissals: MacActivityDismissals { MacActivityDismissals.shared }
    private var trimmedSearch: String { search.trimmingCharacters(in: .whitespacesAndNewlines) }

    // MARK: - Activity buckets

    private struct FamilyEntry: Identifiable {
        enum Kind {
            case workNeedsYou(front: ChatSession?)
            case needsYou
            case working
            case newReply
            case queued
            case recent
        }

        let session: ChatSession
        let kind: Kind
        let listed: Bool
        let quests: [ChatSession]
        var id: String { "\(kindTag)-\(session.id.uuidString)" }
        private var kindTag: String {
            switch kind {
            case .workNeedsYou: "work"
            case .needsYou: "needs"
            case .working: "working"
            case .newReply: "reply"
            case .queued: "queued"
            case .recent: "recent"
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

    private var workNeedsYouEntries: [FamilyEntry] {
        Attention.shared.workNeedingYou(in: model)
            .filter(matchesSearch)
            .map { work in
                let front = work.record.workOf.flatMap { id in model.sessions.first { $0.id == id } }
                return FamilyEntry(session: work, kind: .workNeedsYou(front: front), listed: true, quests: [])
            }
    }

    private var sessionNeedsYouEntries: [FamilyEntry] {
        let list = model.activeSessions.filter {
            $0.record.workOf == nil && $0.isWaitingOnYou && !dismissals.hidesWorking($0) && matchesSearch($0)
        }
        .sorted { $0.record.updatedAt > $1.record.updatedAt }
        return groupFamilies(list, kind: .needsYou)
    }

    private var needsYouEntries: [FamilyEntry] {
        workNeedsYouEntries + sessionNeedsYouEntries
    }

    private var workingEntries: [FamilyEntry] {
        let needsIDs = Set(needsYouEntries.map { $0.session.id })
        let list = model.activeSessions.filter {
            $0.record.workOf == nil
                && ($0.isRunning || $0.hasBackgroundWork)
                && !needsIDs.contains($0.id)
                && !dismissals.hidesWorking($0)
                && matchesSearch($0)
        }
        .sorted { $0.record.updatedAt > $1.record.updatedAt }
        return groupFamilies(list, kind: .working)
    }

    private var replyEntries: [FamilyEntry] {
        let activeIDs = Set((needsYouEntries + workingEntries).flatMap { [$0.session.id] + $0.quests.map(\.id) })
        let list = Attention.shared.activityFinished(in: model).filter {
            !activeIDs.contains($0.id) && !dismissals.hidesReply(for: $0) && matchesSearch($0)
        }
        return groupFamilies(list, kind: .newReply)
    }

    private var queuedEntries: [FamilyEntry] {
        let shownIDs = Set((needsYouEntries + workingEntries + replyEntries).flatMap { [$0.session.id] + $0.quests.map(\.id) })
        return Attention.shared.activityQueued(in: model)
            .filter { !shownIDs.contains($0.id) && !dismissals.hidesQueued($0) && matchesSearch($0) }
            .map { FamilyEntry(session: $0, kind: .queued, listed: true, quests: []) }
    }

    private var recentEntries: [FamilyEntry] {
        guard filter == .all else { return [] }
        let shownIDs = Set((needsYouEntries + workingEntries + replyEntries + queuedEntries).flatMap { [$0.session.id] + $0.quests.map(\.id) })
        return Attention.shared.recentChats(in: model, hours: 12)
            .filter { $0.record.workOf == nil && $0.record.sidequestOf == nil && !shownIDs.contains($0.id) && matchesSearch($0) }
            .prefix(12)
            .map { FamilyEntry(session: $0, kind: .recent, listed: true, quests: []) }
    }

    /// Groups sidequests and Sidechats under their parent session, matching iOS Activity's family cards.
    private func groupFamilies(_ list: [ChatSession], kind: FamilyEntry.Kind) -> [FamilyEntry] {
        let listed = Set(list.map(\.id))
        func parent(of session: ChatSession) -> ChatSession? {
            guard session.record.worktreeBranch == nil, session.record.workOf == nil,
                  let parentID = session.record.sidequestOf ?? session.record.sidechatOf,
                  parentID != session.id else { return nil }
            return model.activeSessions.first { $0.id == parentID }
        }
        var children: [UUID: [ChatSession]] = [:]
        for session in list {
            if let p = parent(of: session) { children[p.id, default: []].append(session) }
        }
        var entries: [FamilyEntry] = []
        var seen = Set<UUID>()
        for session in list {
            let head = parent(of: session) ?? session
            guard seen.insert(head.id).inserted else { continue }
            entries.append(FamilyEntry(session: head, kind: kind, listed: listed.contains(head.id), quests: children[head.id] ?? []))
        }
        return entries
    }

    private var visibleNeedsYou: [FamilyEntry] {
        (filter == .all || filter == .needsYou) ? needsYouEntries : []
    }
    private var visibleWorking: [FamilyEntry] {
        (filter == .all || filter == .working) ? workingEntries : []
    }
    private var visibleReplies: [FamilyEntry] {
        (filter == .all || filter == .replies) ? replyEntries : []
    }
    private var visibleQueued: [FamilyEntry] {
        filter == .all ? queuedEntries : []
    }
    private var visibleRecent: [FamilyEntry] {
        recentEntries
    }

    private var totalPrimaryCount: Int {
        visibleNeedsYou.count + visibleWorking.count + visibleReplies.count + visibleQueued.count
    }

    var body: some View {
        VStack(spacing: 0) {
            header
                .padding(.horizontal, 28)
                .padding(.top, 20)
                .padding(.bottom, 14)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 26) {
                    if totalPrimaryCount == 0 && visibleRecent.isEmpty {
                        emptyState
                            .frame(maxWidth: .infinity)
                            .padding(.top, 64)
                    } else {
                        if totalPrimaryCount == 0 {
                            caughtUpBanner
                        }
                        if !visibleNeedsYou.isEmpty {
                            activitySection(
                                title: "Needs you",
                                count: visibleNeedsYou.count,
                                dotColor: .attention,
                                entries: visibleNeedsYou
                            )
                        }
                        if !visibleWorking.isEmpty {
                            activitySection(
                                title: "Working",
                                count: visibleWorking.count,
                                spinning: true,
                                entries: visibleWorking
                            )
                        }
                        if !visibleReplies.isEmpty {
                            activitySection(
                                title: "New replies",
                                count: visibleReplies.count,
                                dotColor: .blue,
                                entries: visibleReplies
                            )
                        }
                        if !visibleQueued.isEmpty {
                            activitySection(
                                title: "Queued · ready to send",
                                count: visibleQueued.count,
                                icon: "clock",
                                iconColor: ReaderStyleSettings().style.queuedColor,
                                entries: visibleQueued
                            )
                        }
                        if !visibleRecent.isEmpty {
                            if totalPrimaryCount > 0 {
                                Divider().opacity(0.6)
                            }
                            activitySection(
                                title: "Recent",
                                count: visibleRecent.count,
                                dotColor: .secondary.opacity(0.55),
                                entries: visibleRecent
                            )
                        }
                    }
                }
                .padding(.horizontal, 28)
                .padding(.vertical, 22)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("mac-activity-view")
        .onChange(of: model.sessions.map { "\($0.id)-\($0.isRunning)-\($0.queuedItems.count)" }, initial: true) {
            dismissals.reconcile(model.sessions)
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(alignment: .center, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Image(systemName: "waveform.path")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text("Activity")
                        .font(.title2.weight(.bold))
                }
                summaryLine
            }

            Spacer(minLength: 12)

            Picker("Filter activity", selection: $filter) {
                ForEach(Filter.allCases) { item in
                    Text(item.rawValue).tag(item)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 330)

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("Search activity", text: $search)
                    .textFieldStyle(.plain)
                    .font(.callout)
                if !search.isEmpty {
                    Button { search = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear search")
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .frame(width: 190)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))

            Picker("Activity layout", selection: $showsCards) {
                Image(systemName: "square.grid.2x2").tag(true).accessibilityLabel("Cards")
                Image(systemName: "list.bullet").tag(false).accessibilityLabel("List")
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 74)
            .help("Cards or list")

            if !replyEntries.isEmpty {
                Button {
                    markAllRead()
                } label: {
                    Label("Mark All Read", systemImage: "checkmark.circle")
                        .font(.callout.weight(.medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .help("Mark every unseen reply as read")
                .accessibilityIdentifier("activity-mark-all-read")
            }
        }
    }

    private var summaryLine: some View {
        let needs = needsYouEntries.count
        let work = workingEntries.count
        let replies = replyEntries.count
        let queued = queuedEntries.count
        return HStack(spacing: 10) {
            if needs == 0 && work == 0 && replies == 0 && queued == 0 {
                Text("All caught up")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                if needs > 0 {
                    Label("\(needs) needs you", systemImage: "exclamationmark.circle.fill")
                        .foregroundStyle(Color.attention)
                }
                if work > 0 {
                    Label("\(work) working", systemImage: "arrow.trianglehead.2.clockwise")
                        .foregroundStyle(.secondary)
                }
                if replies > 0 {
                    Label("\(replies) new \(replies == 1 ? "reply" : "replies")", systemImage: "circle.fill")
                        .foregroundStyle(.blue)
                }
                if queued > 0 {
                    Label("\(queued) queued", systemImage: "clock")
                        .foregroundStyle(ReaderStyleSettings().style.queuedColor)
                }
            }
        }
        .font(.subheadline.weight(.medium))
    }

    private var caughtUpBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "checkmark.circle.fill")
                .font(.title3)
                .foregroundStyle(.green)
            VStack(alignment: .leading, spacing: 2) {
                Text(trimmedSearch.isEmpty ? "All caught up" : "No matching active items")
                    .font(.headline)
                Text(trimmedSearch.isEmpty
                     ? "Working sessions, requests for you, and new replies appear here as they happen."
                     : "Try a different search or switch the filter back to All.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.primary.opacity(0.08), lineWidth: 1))
    }

    private var emptyState: some View {
        ContentUnavailableView(
            trimmedSearch.isEmpty ? "All caught up" : "No matching activity",
            systemImage: trimmedSearch.isEmpty ? "checkmark.circle" : "magnifyingglass",
            description: Text(trimmedSearch.isEmpty
                              ? "Working sessions, requests for you, and new replies appear here."
                              : "Try another session name, project, Studio, or tag.")
        )
        .accessibilityIdentifier("activity-empty")
    }

    // MARK: - Sections

    @ViewBuilder
    private func activitySection(
        title: String,
        count: Int,
        dotColor: Color? = nil,
        spinning: Bool = false,
        icon: String? = nil,
        iconColor: Color = .secondary,
        entries: [FamilyEntry]
    ) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                if spinning {
                    ActivitySpinner(color: .secondary)
                        .frame(width: 12, height: 12)
                } else if let icon {
                    Image(systemName: icon)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(iconColor)
                } else if let dotColor {
                    Circle()
                        .fill(dotColor)
                        .frame(width: 8, height: 8)
                }
                Text(title)
                    .font(.headline)
                Text("\(count)")
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Color.primary.opacity(0.07), in: Capsule())
                Spacer(minLength: 0)
            }

            if showsCards {
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 310, maximum: 440), spacing: 16, alignment: .top)],
                    alignment: .leading,
                    spacing: 16
                ) {
                    ForEach(entries) { entry in
                        ActivitySessionCard(
                            session: entry.session,
                            kind: entry.kind,
                            listed: entry.listed,
                            quests: entry.quests,
                            open: { openEntry(entry) },
                            openQuest: { openSession($0) },
                            markRead: canMarkRead(entry) ? { markRead(entry) } : nil,
                            dismiss: canDismiss(entry) ? { dismissEntry(entry) } : nil
                        )
                        .contextMenu { cardContextMenu(entry) }
                    }
                }
            } else {
                VStack(spacing: 8) {
                    ForEach(entries) { entry in
                        ActivitySessionRow(
                            session: entry.session,
                            kind: entry.kind,
                            listed: entry.listed,
                            quests: entry.quests,
                            open: { openEntry(entry) },
                            openQuest: { openSession($0) },
                            markRead: canMarkRead(entry) ? { markRead(entry) } : nil,
                            dismiss: canDismiss(entry) ? { dismissEntry(entry) } : nil
                        )
                        .contextMenu { cardContextMenu(entry) }
                    }
                }
            }
        }
    }

    // MARK: - Actions

    @ViewBuilder
    private func cardContextMenu(_ entry: FamilyEntry) -> some View {
        Button { openEntry(entry) } label: {
            Label("Open Session", systemImage: "arrow.up.right.square")
        }
        if canMarkRead(entry) {
            Button { markRead(entry) } label: {
                Label("Mark as Read", systemImage: "checkmark.circle")
            }
        }
        if canDismiss(entry) {
            Button { dismissEntry(entry) } label: {
                Label("Dismiss from Activity", systemImage: "eye.slash")
            }
        }
        Divider()
        menu(entry.session)
    }

    private func canMarkRead(_ entry: FamilyEntry) -> Bool {
        if case .newReply = entry.kind { return true }
        return Attention.shared.unread.contains(entry.session.id)
            || entry.quests.contains { Attention.shared.unread.contains($0.id) }
    }

    private func canDismiss(_ entry: FamilyEntry) -> Bool {
        switch entry.kind {
        case .recent, .workNeedsYou: return false
        case .needsYou, .working, .newReply, .queued: return true
        }
    }

    private func openEntry(_ entry: FamilyEntry) {
        openSession(entry.session)
    }

    private func openSession(_ session: ChatSession) {
        if !Attention.shared.openRecentChat(session.id, in: model) {
            model.showingActivity = false
            model.selectedID = session.id
            Attention.shared.markSeen(session.id)
        }
    }

    private func markRead(_ entry: FamilyEntry) {
        Attention.shared.markSeen(entry.session.id)
        for quest in entry.quests {
            Attention.shared.markSeen(quest.id)
        }
    }

    private func markAllRead() {
        for entry in replyEntries {
            markRead(entry)
        }
    }

    private func dismissEntry(_ entry: FamilyEntry) {
        switch entry.kind {
        case .working, .needsYou:
            dismissals.dismissWorking(entry.session)
            for quest in entry.quests { dismissals.dismissWorking(quest) }
        case .newReply:
            dismissals.dismissReply(entry.session)
            for quest in entry.quests { dismissals.dismissReply(quest) }
        case .queued:
            dismissals.dismissQueued(entry.session)
        case .recent, .workNeedsYou:
            break
        }
    }

    // MARK: - Card & Row Views

    private struct ActivitySessionCard: View {
        @Environment(AppModel.self) private var model
        let session: ChatSession
        let kind: FamilyEntry.Kind
        let listed: Bool
        let quests: [ChatSession]
        let open: () -> Void
        let openQuest: (ChatSession) -> Void
        let markRead: (() -> Void)?
        let dismiss: (() -> Void)?
        @State private var hovered = false

        private let appearance = ReaderStyleSettings()

        private var isNeedsYou: Bool {
            switch kind {
            case .needsYou, .workNeedsYou: true
            default: session.isWaitingOnYou
            }
        }

        private var isWorking: Bool {
            if case .working = kind { return true }
            return session.isRunning || session.hasBackgroundWork || quests.contains { $0.isRunning }
        }

        private var isNewReply: Bool {
            if case .newReply = kind { return true }
            return Attention.shared.unread.contains(session.id)
        }

        private var displayTitle: String {
            if case .workNeedsYou(let front) = kind, let front {
                return front.record.projectFolder != nil ? front.projectName : front.title
            }
            return session.record.projectFolder != nil ? session.projectName : session.title
        }

        private var workSubtitle: String? {
            if case .workNeedsYou = kind { return "Needs you in \(session.title)" }
            return nil
        }

        private var placeBadge: (text: String, icon: String)? {
            if let studio = model.studio(for: session) { return (studio.name, "paintpalette") }
            if let branch = session.record.worktreeBranch { return (branch, "arrow.triangle.branch") }
            if session.record.projectFolder != nil { return ("Project", "folder") }
            return ("Chat", "bubble.left")
        }

        private var projectIcon: NSImage? {
            let folder: String?
            if case .workNeedsYou(let front) = kind {
                folder = front?.record.projectFolder ?? session.record.projectFolder
            } else {
                folder = session.record.projectFolder
            }
            return folder.flatMap { ProjectIcons.shared.icons[$0] }
        }

        private var previewText: String {
            if isNeedsYou, let pending = session.pendingRequests.first {
                if let q = pending.questions?.first?.question, !q.isEmpty { return q }
                if !pending.text.isEmpty { return pending.text }
            }
            if case .queued = kind, let first = session.queuedItems.first {
                let text = first.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { return text }
                if let n = first.attachments?.count, n > 0 { return "\(n) queued attachment\(n == 1 ? "" : "s")" }
            }
            if isWorking {
                if let action = session.listSummary?.action, !action.isEmpty {
                    return action
                }
                if let last = session.items.last(where: { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
                    let clean = last.text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
                    return String(clean.prefix(220))
                }
            }
            let note = StudioSessionSummary.note(session, limit: 240)
            if note != "No replies yet" { return note }
            if let preview = session.listSummary?.preview, !preview.isEmpty { return String(preview.prefix(220)) }
            return note
        }

        private var thumbnail: NSImage? {
            ThreadThumbnails.shared.images[session.id]
        }

        private var messageCount: Int {
            session.listSummary?.messageCount ?? session.items.filter { $0.kind == .user || $0.kind == .assistant }.count
        }

        var body: some View {
            VStack(alignment: .leading, spacing: 10) {
                // Top row: icons + place + status pill
                HStack(alignment: .center, spacing: 8) {
                    HStack(spacing: 6) {
                        if let icon = projectIcon {
                            Image(nsImage: icon)
                                .resizable()
                                .scaledToFit()
                                .frame(width: 24, height: 24)
                                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))
                            SessionProviderIcon(session: session, size: 15)
                        } else {
                            SessionProviderIcon(session: session, size: 20)
                        }
                    }

                    if let place = placeBadge {
                        Label(place.text, systemImage: place.icon)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2.5)
                            .background(Color.primary.opacity(0.06), in: Capsule())
                    }

                    Spacer(minLength: 4)

                    if !session.queuedItems.isEmpty {
                        QueuedCountBadge(count: session.queuedItems.count, isRunning: session.isRunning, accent: appearance.style.queuedColor)
                    }

                    statusPill
                }

                // Title + preview (+ optional thumbnail on the right)
                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(displayTitle)
                            .font(.headline)
                            .lineLimit(2)
                            .frame(maxWidth: .infinity, alignment: .leading)

                        if let workSubtitle {
                            Text(workSubtitle)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Color.attention)
                                .lineLimit(1)
                        }

                        if isNeedsYou {
                            HStack(alignment: .top, spacing: 6) {
                                Image(systemName: "hand.raised.fill")
                                    .font(.caption2)
                                    .foregroundStyle(Color.attention)
                                    .padding(.top, 2)
                                Text(previewText)
                                    .font(.callout)
                                    .foregroundStyle(.primary)
                                    .lineLimit(3)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 7)
                            .background(Color.attention.opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        } else {
                            Text(previewText)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .lineLimit(3)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }

                    if let thumbnail {
                        Image(nsImage: thumbnail)
                            .resizable()
                            .scaledToFill()
                            .frame(width: 68, height: 68)
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.5))
                    }
                }

                // Nested sidequests / sidechats with activity
                if !quests.isEmpty {
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(quests) { quest in
                            questPill(quest)
                        }
                    }
                }

                Spacer(minLength: 0)

                // Footer: tags/metadata + hover quick actions
                HStack(alignment: .center, spacing: 8) {
                    if !session.tags.isEmpty {
                        TagPills(tags: Array(session.tags.prefix(3)))
                            .lineLimit(1)
                    } else {
                        Text("\(session.record.provider.label) · \(messageCount) \(messageCount == 1 ? "msg" : "msgs")")
                            .font(.caption)
                            .foregroundStyle(Color.metadata)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 4)

                    if hovered {
                        HStack(spacing: 4) {
                            if let markRead {
                                quickButton(icon: "checkmark", help: "Mark as read", tint: .blue, action: markRead)
                            }
                            if let dismiss {
                                quickButton(icon: "xmark", help: "Dismiss from Activity", tint: nil, action: dismiss)
                            }
                        }
                    } else {
                        Text(ShortAge.string(since: session.lastActivity))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(Color.metadata)
                    }
                }
                .frame(height: 22)
            }
            .padding(14)
            .frame(maxWidth: .infinity, minHeight: 150, alignment: .topLeading)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color.primary.opacity(hovered ? 0.085 : 0.05))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(
                        isNeedsYou ? Color.attention
                            : isNewReply ? Color.blue.opacity(hovered ? 0.55 : 0.35)
                            : Color.primary.opacity(hovered ? 0.24 : 0.11),
                        lineWidth: isNeedsYou ? 2 : 1
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .onTapGesture(perform: open)
            .onHover { hovered = $0 }
            .task(id: session.record.projectFolder) { ProjectIcons.shared.load(session.record.projectFolder) }
            .task(id: ThreadThumbnails.key(session)) { ThreadThumbnails.shared.refresh(session) }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(displayTitle), \(statusText)")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { open() }
            .accessibilityIdentifier("activity-card-\(session.id.uuidString)")
        }

        private var statusText: String {
            if isNeedsYou { return "Needs you" }
            if isWorking { return session.hasBackgroundWork && !session.isRunning ? "Background work" : "Working" }
            if isNewReply { return "New reply" }
            if case .queued = kind { return "Queued" }
            return "Recent"
        }

        @ViewBuilder
        private var statusPill: some View {
            if isNeedsYou {
                HStack(spacing: 4) {
                    Circle().fill(Color.attention).frame(width: 6, height: 6)
                    Text("Needs you")
                }
                .font(.caption2.weight(.semibold))
                .foregroundStyle(Color.attention)
                .padding(.horizontal, 7)
                .padding(.vertical, 2.5)
                .background(Color.attention.opacity(0.14), in: Capsule())
            } else if isWorking {
                HStack(spacing: 5) {
                    ActivitySpinner(color: appearance.style.color(for: session))
                        .frame(width: 9, height: 9)
                    Text(session.hasBackgroundWork && !session.isRunning ? "Background" : "Working")
                }
                .font(.caption2.weight(.semibold))
                .foregroundStyle(appearance.style.color(for: session))
                .padding(.horizontal, 7)
                .padding(.vertical, 2.5)
                .background(appearance.style.color(for: session).opacity(0.13), in: Capsule())
            } else if isNewReply {
                HStack(spacing: 4) {
                    Circle().fill(.blue).frame(width: 6, height: 6)
                    Text("New reply")
                }
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.blue)
                .padding(.horizontal, 7)
                .padding(.vertical, 2.5)
                .background(Color.blue.opacity(0.13), in: Capsule())
            } else if case .queued = kind {
                Text("Ready to send")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(appearance.style.queuedColor)
            }
        }

        private func questPill(_ quest: ChatSession) -> some View {
            let name = quest.title.hasPrefix("Sidequest · ") ? String(quest.title.dropFirst("Sidequest · ".count)) : quest.title
            return Button { openQuest(quest) } label: {
                HStack(spacing: 6) {
                    Image(systemName: quest.record.sidequestOf != nil ? "point.topleft.down.to.point.bottomright.curvepath" : "bubble.left.and.bubble.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(appearance.style.color(for: quest))
                    Text(name)
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if quest.isRunning {
                        ActivitySpinner(color: appearance.style.color(for: quest))
                            .frame(width: 9, height: 9)
                    } else if Attention.shared.unread.contains(quest.id) {
                        Circle().fill(.blue).frame(width: 6, height: 6)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Open \(name)")
        }

        private func quickButton(icon: String, help: String, tint: Color?, action: @escaping () -> Void) -> some View {
            Button(action: action) {
                Image(systemName: icon)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(tint ?? .secondary)
                    .frame(width: 22, height: 22)
                    .background(Circle().fill((tint ?? Color.primary).opacity(tint != nil ? 0.14 : 0.08)))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help(help)
        }
    }

    private struct ActivitySessionRow: View {
        @Environment(AppModel.self) private var model
        let session: ChatSession
        let kind: FamilyEntry.Kind
        let listed: Bool
        let quests: [ChatSession]
        let open: () -> Void
        let openQuest: (ChatSession) -> Void
        let markRead: (() -> Void)?
        let dismiss: (() -> Void)?
        @State private var hovered = false

        private let appearance = ReaderStyleSettings()

        private var isNeedsYou: Bool {
            switch kind {
            case .needsYou, .workNeedsYou: true
            default: session.isWaitingOnYou
            }
        }

        private var isWorking: Bool {
            if case .working = kind { return true }
            return session.isRunning || session.hasBackgroundWork || quests.contains { $0.isRunning }
        }

        private var isNewReply: Bool {
            if case .newReply = kind { return true }
            return Attention.shared.unread.contains(session.id)
        }

        private var displayTitle: String {
            if case .workNeedsYou(let front) = kind, let front {
                return front.record.projectFolder != nil ? front.projectName : front.title
            }
            return session.record.projectFolder != nil ? session.projectName : session.title
        }

        private var subtitle: String {
            if case .workNeedsYou = kind { return "Needs you in \(session.title)" }
            if isNeedsYou, let pending = session.pendingRequests.first {
                return pending.questions?.first?.question ?? pending.text
            }
            if isWorking, let action = session.listSummary?.action, !action.isEmpty {
                return action
            }
            return StudioSessionSummary.note(session, limit: 160)
        }

        var body: some View {
            HStack(spacing: 12) {
                SessionProviderIcon(session: session, size: 18)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(displayTitle)
                            .font(.callout.weight(.semibold))
                            .lineLimit(1)
                        if let studio = model.studio(for: session) {
                            Text(studio.name)
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(Color.primary.opacity(0.06), in: Capsule())
                        }
                        ForEach(quests) { quest in
                            let qName = quest.title.hasPrefix("Sidequest · ") ? String(quest.title.dropFirst("Sidequest · ".count)) : quest.title
                            Button { openQuest(quest) } label: {
                                Label(qName, systemImage: "point.topleft.down.to.point.bottomright.curvepath")
                                    .font(.caption2)
                                    .foregroundStyle(appearance.style.color(for: quest))
                                    .lineLimit(1)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1.5)
                                    .background(appearance.style.color(for: quest).opacity(0.12), in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(isNeedsYou ? Color.attention : .secondary)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if !session.queuedItems.isEmpty {
                    QueuedCountBadge(count: session.queuedItems.count, isRunning: session.isRunning, accent: appearance.style.queuedColor)
                }

                if hovered {
                    if let markRead {
                        Button("Mark Read", action: markRead)
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                    }
                    if let dismiss {
                        Button { dismiss() } label: {
                            Image(systemName: "xmark")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("Dismiss from Activity")
                    }
                } else {
                    if isWorking {
                        ActivitySpinner(color: appearance.style.color(for: session))
                            .frame(width: 11, height: 11)
                    } else if isNeedsYou {
                        Circle().fill(Color.attention).frame(width: 7, height: 7)
                    } else if isNewReply {
                        Circle().fill(.blue).frame(width: 7, height: 7)
                    }
                    Text(ShortAge.string(since: session.lastActivity))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(Color.metadata)
                        .frame(minWidth: 28, alignment: .trailing)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(Color.primary.opacity(hovered ? 0.08 : 0.045), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(isNeedsYou ? Color.attention : Color.primary.opacity(hovered ? 0.2 : 0.08), lineWidth: isNeedsYou ? 1.5 : 1)
            )
            .needsYouBar(isNeedsYou)
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .onTapGesture(perform: open)
            .onHover { hovered = $0 }
        }
    }
}
