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

/// Activity sidebar for the desktop split layout: shows session cards (or list rows) on the left
/// grouped by Needs You, Working, New Replies, Queued, and Recent, while the open session stays
/// visible on the right.
struct ActivitySidebar: View {
    @Environment(AppModel.self) private var model
    @AppStorage("sidebarRowSpacing") private var sidebarRowSpacing = 0.0
    let search: String
    let cards: Bool
    let menu: (ChatSession) -> AnyView

    private let appearance = ReaderStyleSettings()
    private var desk: DeskModel { .shared }
    private var dismissals: MacActivityDismissals { MacActivityDismissals.shared }
    private var trimmedSearch: String { search.trimmingCharacters(in: .whitespacesAndNewlines) }

    private struct ActivityAssistantItem: Identifiable {
        let id: UUID
        let sessionID: UUID
        let name: String
        let scopeLabel: String
        let assistant: Companion.DeskAssistant?
        let session: ChatSession?
    }

    private var assistantItems: [ActivityAssistantItem] {
        let needle = trimmedSearch
        var items: [ActivityAssistantItem] = []
        var seenSessions = Set<UUID>()

        for assistant in desk.assistants {
            let session = model.sessions.first { $0.id == assistant.sessionID }
            if !needle.isEmpty {
                let haystack = [assistant.name, assistant.scopeLabel, assistant.lastSummary ?? "", session?.title ?? ""]
                guard haystack.contains(where: { $0.localizedCaseInsensitiveContains(needle) }) else { continue }
            }
            seenSessions.insert(assistant.sessionID)
            items.append(ActivityAssistantItem(
                id: assistant.id,
                sessionID: assistant.sessionID,
                name: assistant.name,
                scopeLabel: assistant.scopeLabel,
                assistant: assistant,
                session: session
            ))
        }

        for session in model.sidebarAssistants where !seenSessions.contains(session.id) {
            if !needle.isEmpty {
                guard matchesSearch(session) else { continue }
            }
            seenSessions.insert(session.id)
            items.append(ActivityAssistantItem(
                id: session.record.assistantID ?? session.id,
                sessionID: session.id,
                name: session.title,
                scopeLabel: model.studio(for: session)?.name ?? session.projectName,
                assistant: nil,
                session: session
            ))
        }

        return items
    }

    private func isAssistantSession(_ session: ChatSession) -> Bool {
        if session.record.assistantID != nil { return true }
        return desk.assistants.contains { $0.sessionID == session.id }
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

    private var workNeedsYouEntries: [Entry] {
        Attention.shared.workNeedingYou(in: model)
            .filter(matchesSearch)
            .map { work in
                let front = work.record.workOf.flatMap { id in model.sessions.first { $0.id == id } }
                return Entry(session: work, kind: .workNeedsYou(front: front), quests: [])
            }
    }

    private var sessionNeedsYouEntries: [Entry] {
        let list = model.activeSessions.filter {
            $0.record.workOf == nil && !isAssistantSession($0) && $0.isWaitingOnYou && !dismissals.hidesWorking($0) && matchesSearch($0)
        }
        .sorted { $0.record.updatedAt > $1.record.updatedAt }
        return groupFamilies(list, kind: .needsYou)
    }

    private var needsYouEntries: [Entry] {
        workNeedsYouEntries + sessionNeedsYouEntries
    }

    private var workingEntries: [Entry] {
        let needsIDs = Set(needsYouEntries.map { $0.session.id })
        let list = model.activeSessions.filter {
            $0.record.workOf == nil
                && !isAssistantSession($0)
                && ($0.isRunning || $0.hasBackgroundWork)
                && !needsIDs.contains($0.id)
                && !dismissals.hidesWorking($0)
                && matchesSearch($0)
        }
        .sorted { $0.record.updatedAt > $1.record.updatedAt }
        return groupFamilies(list, kind: .working)
    }

    private var replyEntries: [Entry] {
        let activeIDs = Set((needsYouEntries + workingEntries).flatMap { [$0.session.id] + $0.quests.map(\.id) })
        let list = Attention.shared.activityFinished(in: model).filter {
            !isAssistantSession($0) && !activeIDs.contains($0.id) && !dismissals.hidesReply(for: $0) && matchesSearch($0)
        }
        return groupFamilies(list, kind: .newReply)
    }

    private var queuedEntries: [Entry] {
        let shownIDs = Set((needsYouEntries + workingEntries + replyEntries).flatMap { [$0.session.id] + $0.quests.map(\.id) })
        return Attention.shared.activityQueued(in: model)
            .filter { !isAssistantSession($0) && !shownIDs.contains($0.id) && !dismissals.hidesQueued($0) && matchesSearch($0) }
            .map { Entry(session: $0, kind: .queued, quests: []) }
    }

    private var recentEntries: [Entry] {
        let shownIDs = Set((needsYouEntries + workingEntries + replyEntries + queuedEntries).flatMap { [$0.session.id] + $0.quests.map(\.id) })
        return Attention.shared.recentChats(in: model, hours: 12)
            .filter { $0.record.workOf == nil && $0.record.sidequestOf == nil && !isAssistantSession($0) && !shownIDs.contains($0.id) && matchesSearch($0) }
            .prefix(12)
            .map { Entry(session: $0, kind: .recent, quests: []) }
    }

    /// Groups sidequests and Sidechats under their parent session when the parent is active,
    /// matching how desktop cards and iOS Activity fold families.
    private func groupFamilies(_ list: [ChatSession], kind: Entry.Kind) -> [Entry] {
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
        var entries: [Entry] = []
        var seen = Set<UUID>()
        for session in list {
            let head = parent(of: session) ?? session
            guard seen.insert(head.id).inserted else { continue }
            entries.append(Entry(session: head, kind: kind, quests: children[head.id] ?? []))
        }
        return entries
    }

    private var activeCount: Int {
        needsYouEntries.count + workingEntries.count + replyEntries.count + queuedEntries.count
    }

    var body: some View {
        let assistants = assistantItems
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                if !assistants.isEmpty {
                    assistantsSection(assistants)
                    if activeCount > 0 || !recentEntries.isEmpty {
                        Divider().opacity(0.45).padding(.vertical, 2)
                    }
                }

                if activeCount == 0 && recentEntries.isEmpty {
                    if assistants.isEmpty {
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
                        }
                        .padding(.horizontal, 4)
                        .padding(.top, 2)
                    }

                    if !needsYouEntries.isEmpty {
                        sectionView(
                            title: "Needs you",
                            count: needsYouEntries.count,
                            dotColor: .attention,
                            entries: needsYouEntries
                        )
                    }

                    if !workingEntries.isEmpty {
                        sectionView(
                            title: "Working",
                            count: workingEntries.count,
                            spinning: true,
                            entries: workingEntries
                        )
                    }

                    if !replyEntries.isEmpty {
                        sectionView(
                            title: "New replies",
                            count: replyEntries.count,
                            dotColor: .blue,
                            trailingAction: ("Mark read", { markAllRead() }),
                            entries: replyEntries
                        )
                    }

                    if !queuedEntries.isEmpty {
                        sectionView(
                            title: "Queued",
                            count: queuedEntries.count,
                            icon: "clock",
                            iconColor: appearance.style.queuedColor,
                            entries: queuedEntries
                        )
                    }

                    if !recentEntries.isEmpty {
                        if activeCount > 0 {
                            Divider().opacity(0.45).padding(.vertical, 2)
                        }
                        sectionView(
                            title: "Recent",
                            count: recentEntries.count,
                            dotColor: .secondary.opacity(0.45),
                            entries: recentEntries
                        )
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
        }
        .accessibilityLabel("Activity")
        .accessibilityIdentifier("mac-activity-sidebar")
        .onAppear { desk.appeared() }
        .onDisappear { desk.disappeared() }
        .onChange(of: model.sessions.map { "\($0.id)-\($0.isRunning)-\($0.queuedItems.count)" }, initial: true) {
            dismissals.reconcile(model.sessions)
        }
    }

    // MARK: - Assistants section

    private func assistantsSection(_ items: [ActivityAssistantItem]) -> some View {
        let columns = Array(repeating: GridItem(.flexible(), spacing: 10, alignment: .center), count: 3)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Text("Assistants")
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
                    assistantCircle(item)
                }
            }
            .padding(.horizontal, 4)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("activity-assistants-section")
    }

    private func assistantCircle(_ item: ActivityAssistantItem) -> some View {
        let session = item.session
        let selected = model.selectedID == item.sessionID
        let modelColor = session.map { appearance.style.color(for: $0) } ?? Color.accentColor
        let running = session?.isRunning == true || (item.assistant.map { $0.isRunning == true || desk.runningAssistants.contains($0.id) } ?? false)
        let waiting = session?.isWaitingOnYou == true
        let unread = Attention.shared.unread.contains(item.sessionID)
        let hasQueued = !(session?.queuedItems.isEmpty ?? true)
        let modelLabel = session?.record.provider.label ?? session?.record.backend.label ?? ""
        let helpParts = [
            item.name,
            (!item.scopeLabel.isEmpty && item.scopeLabel.caseInsensitiveCompare(item.name) != .orderedSame) ? item.scopeLabel : nil,
            modelLabel.isEmpty ? nil : modelLabel
        ].compactMap { $0 }

        return Button {
            if let session {
                open(session)
            } else {
                Task { await desk.openWhenListed(item.sessionID, in: model) }
            }
        } label: {
            ZStack(alignment: .bottomTrailing) {
                ZStack {
                    if let assistant = item.assistant {
                        DeskAssistantAvatar(assistant: assistant, size: 52)
                    } else {
                        Circle()
                            .fill(modelColor.opacity(0.16))
                            .frame(width: 52, height: 52)
                            .overlay {
                                Image(systemName: "person.fill")
                                    .font(.system(size: 22, weight: .semibold))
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
                        .fill(appearance.style.queuedColor)
                        .frame(width: 11, height: 11)
                        .overlay(Circle().stroke(Color(nsColor: .windowBackgroundColor), lineWidth: 2))
                }
            }
        }
        .buttonStyle(.plain)
        .help(helpParts.joined(separator: " \u{00B7} "))
        .accessibilityLabel(helpParts.joined(separator: ", "))
        .accessibilityIdentifier("activity-assistant-\(item.id.uuidString)")
        .contextMenu {
            if unread {
                Button { Attention.shared.markSeen(item.sessionID) } label: {
                    Label("Mark as Read", systemImage: "checkmark.circle")
                }
            }
            if let assistant = item.assistant {
                Button("Check Now") { Task { await desk.runAssistant(assistant.id) } }
                    .disabled(running)
            }
            if let session {
                if unread || item.assistant != nil { Divider() }
                menu(session)
            }
        }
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
        entries: [Entry]
    ) -> some View {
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
            }
            .padding(.horizontal, 4)

            if cards {
                CardRows(items: entries) { cardItem($0) }
            } else {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(entries) { entry in
                        rowItem(entry)
                    }
                }
            }
        }
    }

    private func cardItem(_ entry: Entry) -> some View {
        ThreadCard(
            session: entry.session,
            expanded: false,
            iconOnly: false,
            selected: model.selectedID == entry.session.id,
            showsThumbnail: false
        ) {
            open(entry.session)
        }
        .contextMenu { entryMenu(entry) }
    }

    private func rowItem(_ entry: Entry) -> some View {
        let selected = model.selectedID == entry.session.id
        return SidebarRow(session: entry.session, shortcut: nil)
            .padding(.horizontal, 8)
            .padding(.vertical, sidebarRowSpacing / 2 + 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(selected ? SessionMarks.selectedFill : Color.clear)
                    .needsYouBar(entry.session.isWaitingOnYou)
            )
            .contentShape(Rectangle())
            .onTapGesture { open(entry.session) }
            .contextMenu { entryMenu(entry) }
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
        case .recent, .workNeedsYou: return false
        case .needsYou, .working, .newReply, .queued: return true
        }
    }

    private func markRead(_ entry: Entry) {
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
        case .recent, .workNeedsYou:
            break
        }
    }
}
