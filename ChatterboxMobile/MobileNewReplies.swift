import Observation
import SwiftUI
import UIKit

/// Which chats' replies you've seen on this phone: a chat's finished replies count as new until
/// you open it here. Starts caught up, so the first launch doesn't list old replies.
@MainActor
@Observable
final class MobileSeenReplies {
    static let shared = MobileSeenReplies()
    private let key = "mobileSeenReplies"
    private let remoteKey = "mobileRemoteSeenReplies"
    private let baselineKey = "mobileSeenRepliesSince"
    private var seen: [String: Date]
    private var remoteSeen: [String: Date]
    private let baseline: Date

    private init() {
        let defaults = UserDefaults.standard
        if let saved = defaults.object(forKey: baselineKey) as? Date { baseline = saved }
        else { baseline = Date(); defaults.set(baseline, forKey: baselineKey) }
        seen = (defaults.dictionary(forKey: key) as? [String: Date]) ?? [:]
        remoteSeen = (defaults.dictionary(forKey: remoteKey) as? [String: Date]) ?? [:]
    }

    func isNew(_ completion: Companion.TurnCompletion) -> Bool {
        let id = completion.chatID.uuidString
        return completion.endedAt > max(baseline, max(seen[id] ?? .distantPast, remoteSeen[id] ?? .distantPast))
    }

    func markSeen(_ chat: UUID) {
        seen[chat.uuidString] = Date()
        // Keep the record small: chats seen in the last 30 days.
        let cutoff = Date().addingTimeInterval(-30 * 86400)
        seen = seen.filter { $0.value > cutoff }
        UserDefaults.standard.set(seen, forKey: key)
        MobileWidgetSync.refresh()
    }

    /// Merges read timestamps from the Mac service so replies viewed on desktop clear here too
    /// without altering this phone's local "opened on this phone" recents list.
    func mergeServerSeen(_ serverSeen: [String: Date]?) {
        guard let serverSeen, !serverSeen.isEmpty else { return }
        var changed = false
        for (id, date) in serverSeen {
            if date > (remoteSeen[id] ?? .distantPast) {
                remoteSeen[id] = date
                changed = true
            }
        }
        guard changed else { return }
        let cutoff = Date().addingTimeInterval(-30 * 86400)
        remoteSeen = remoteSeen.filter { $0.value > cutoff }
        UserDefaults.standard.set(remoteSeen, forKey: remoteKey)
        MobileWidgetSync.refresh()
    }

    /// Cross-device recent threads (matching Mac Activity's 12-hour window) combined with threads
    /// opened on this phone, sorted by whichever timestamp is newer (`updatedAt` vs phone open time).
    func recent(in chats: [Companion.ChatSummary], excluding activityIDs: Set<UUID>, hours: TimeInterval = 12, limit: Int = 12) -> [Companion.ChatSummary] {
        let cutoff = Date().addingTimeInterval(-hours * 3600)
        let byID = Dictionary(chats.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return chats.filter { chat in
            chat.workOf == nil
                && ChatListView.nestingParent(chat, in: byID) == nil
                && !activityIDs.contains(chat.id)
                && (chat.updatedAt >= cutoff || seen[chat.id.uuidString] != nil)
        }
        .sorted { a, b in
            let ta = max(a.updatedAt, seen[a.id.uuidString] ?? .distantPast)
            let tb = max(b.updatedAt, seen[b.id.uuidString] ?? .distantPast)
            return ta == tb ? a.id.uuidString < b.id.uuidString : ta > tb
        }
        .prefix(limit).map { $0 }
    }

    /// The newest unseen reply of each chat, newest first.
    func newest(in activity: [Companion.TurnCompletion], limit: Int) -> [Companion.TurnCompletion] {
        var chats = Set<UUID>()
        return activity.sorted { $0.endedAt > $1.endedAt }
            .filter { isNew($0) && chats.insert($0.chatID).inserted }
            .prefix(limit).map { $0 }
    }
}

/// Phone-local Activity visibility, separate from read state and the saved conversation.
@MainActor
@Observable
final class MobileActivityDismissals {
    static let shared = MobileActivityDismissals()
    private let defaults: UserDefaults
    private let key = "mobileActivityDismissals"
    private struct Record: Codable {
        var through: Date?
        var running: String?
        var savedAt: Date
    }
    private var records: [String: Record]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        records = defaults.data(forKey: key).flatMap { try? JSONDecoder().decode([String: Record].self, from: $0) } ?? [:]
    }

    func hides(_ reply: Companion.TurnCompletion) -> Bool {
        reply.endedAt <= (records[reply.chatID.uuidString]?.through ?? .distantPast)
    }

    func hides(_ chat: Companion.ChatSummary, activity: [Companion.TurnCompletion]) -> Bool {
        records[chat.id.uuidString]?.running == runningKey(chat, activity: activity)
    }

    func dismiss(_ chat: Companion.ChatSummary, reply: Companion.TurnCompletion?, activity: [Companion.TurnCompletion]) {
        let id = chat.id.uuidString
        var record = records[id] ?? Record(savedAt: Date())
        if let reply { record.through = max(record.through ?? .distantPast, reply.endedAt) }
        else { record.running = runningKey(chat, activity: activity) }
        record.savedAt = Date()
        records[id] = record
        save()
    }

    /// Older Macs omit turnStartedAt: observing an idle chat clears the running dismissal.
    func reconcile(_ chats: [Companion.ChatSummary]) {
        let active = Set(chats.filter { $0.isRunning || ($0.queuedCount ?? 0) > 0 }.map { $0.id.uuidString })
        var changed = false
        for id in Array(records.keys) where !active.contains(id) && records[id]?.running != nil {
            records[id]?.running = nil
            changed = true
        }
        if changed { save() }
    }

    private func runningKey(_ chat: Companion.ChatSummary, activity: [Companion.TurnCompletion]) -> String {
        if let start = chat.turnStartedAt { return "turn:\(start.timeIntervalSince1970)" }
        let last = activity.filter { $0.chatID == chat.id }.max { $0.endedAt < $1.endedAt }
        return "after:\(last?.id.uuidString ?? "first")"
    }

    private func save() {
        let cutoff = Date().addingTimeInterval(-30 * 86400)
        records = records.filter { $0.value.savedAt > cutoff }
        if let data = try? JSONEncoder().encode(records) { defaults.set(data, forKey: key) }
    }
}

/// Working sessions first, then three unread replies. Swipes affect this Activity list only
/// unless the person explicitly chooses Archive or confirms Delete.
struct MobileNewReplies: View {
    @MainActor static let shortRelativeFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        return formatter
    }()
    /// The open Duo's search field, at the top of what scrolls (ChatListView's ListSearch).
    @Environment(\.listSearchField) private var listSearchField
    @Environment(\.horizontalSizeClass) private var sizeClass
    /// The same setting the list's own layout follows (ChatListView's showsCards).
    @AppStorage("mobileChatListCards") private var cardsSetting = false
    let activity: [Companion.TurnCompletion]
    var chats: [Companion.ChatSummary] = []
    let summary: (UUID) -> Companion.ChatSummary?
    let open: (Companion.ChatSummary) -> Void
    let rename: (Companion.ChatSummary) -> Void
    var headingInset: CGFloat = 4
    /// The Activity tab shows every unread reply and cannot be collapsed.
    var dedicated = false
    var query = ""
    var cards = false
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(MobileStore.self) private var store
    @AppStorage("mobileActivityExpanded") private var expanded = true
    @AppStorage("mobileChatterboxExpanded") private var chatterboxExpanded = false
    @State private var pending: ManagementAction?
    @State private var problem: String?
    @State private var busy = Set<UUID>()
    @State private var showingPressure = false
    @State private var agentsWidth: CGFloat = 0

    private struct ManagementAction: Identifiable {
        let chat: Companion.ChatSummary
        let deleting: Bool
        var id: UUID { chat.id }
    }

    private struct ActivityAgentItem: Identifiable {
        let id: UUID
        let sessionID: UUID
        let name: String
        let scopeLabel: String
        let agent: Companion.DeskAgent?
        let chat: Companion.ChatSummary?
    }

    private var deskAgents: [Companion.DeskAgent] {
        store.latestDesk?.agents ?? []
    }

    private var studioNameByChatID: [UUID: String] {
        var map: [UUID: String] = [:]
        for group in store.chatList?.groups ?? [] where group.kind == .studio {
            for chat in group.chats { map[chat.id] = group.title }
        }
        return map
    }

    private func isAgentSession(_ chat: Companion.ChatSummary) -> Bool {
        if chat.agentID != nil { return true }
        return deskAgents.contains { $0.sessionID == chat.id }
    }

    private var agentItems: [ActivityAgentItem] {
        guard dedicated else { return [] }
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let byID = Dictionary(chats.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var items: [ActivityAgentItem] = []
        var seenSessions = Set<UUID>()

        for agent in deskAgents {
            let chat = byID[agent.sessionID]
            if !needle.isEmpty {
                let haystack = [agent.name, agent.allScopesLabel, agent.lastSummary ?? "", chat?.title ?? ""]
                guard haystack.contains(where: { $0.localizedCaseInsensitiveContains(needle) }) else { continue }
            }
            seenSessions.insert(agent.sessionID)
            items.append(ActivityAgentItem(
                id: agent.id,
                sessionID: agent.sessionID,
                name: agent.name,
                scopeLabel: agent.displayScopeLabel,
                agent: agent,
                chat: chat
            ))
        }

        for chat in chats where chat.agentID != nil && !seenSessions.contains(chat.id) {
            if !needle.isEmpty, !matches(chat) { continue }
            seenSessions.insert(chat.id)
            items.append(ActivityAgentItem(
                id: chat.agentID ?? chat.id,
                sessionID: chat.id,
                name: chat.title,
                scopeLabel: studioNameByChatID[chat.id] ?? chat.project ?? "",
                agent: nil,
                chat: chat
            ))
        }
        return items
    }

    // Worktrees, work threads, sidequests, and Sidechats all flow into Activity and nest inside
    // their parent's card when the parent is present. Dedicated Activity excludes Agent sessions
    // from the sections below since Agents have their own circle grid at the top (matching Mac).
    private var replies: [Companion.TurnCompletion] {
        MobileSeenReplies.shared.newest(in: activity.filter { completion in
            guard let chat = summary(completion.chatID) else { return false }
            if dedicated, isAgentSession(chat) { return false }
            return matches(chat) && !MobileActivityDismissals.shared.hides(completion)
        }, limit: dedicated ? .max : 3)
    }
    private var working: [Companion.ChatSummary] {
        chats.filter { chat in
            if dedicated, isAgentSession(chat) { return false }
            let hasWork = chat.isWaitingOnYou || chat.isRunning || !(chat.activeSubagents?.isEmpty ?? true)
            return hasWork && matches(chat) && !MobileActivityDismissals.shared.hides(chat, activity: activity)
        }
        .sorted { a, b in
            if a.isWaitingOnYou != b.isWaitingOnYou { return a.isWaitingOnYou }
            return a.updatedAt > b.updatedAt
        }
    }
    /// Idle sessions that still have queued prompts waiting to be sent (dedicated Activity only;
    /// never counted as working/turning and never shown with a spinner).
    private var queuedReady: [Companion.ChatSummary] {
        guard dedicated else { return [] }
        return chats.filter { chat in
            !isAgentSession(chat)
                && !chat.isRunning && !chat.isWaitingOnYou
                && (chat.queuedCount ?? 0) > 0
                && matches(chat)
                && !MobileActivityDismissals.shared.hides(chat, activity: activity)
        }
        .sorted { $0.updatedAt > $1.updatedAt }
    }

    private func matches(_ chat: Companion.ChatSummary) -> Bool {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return true }
        let studio = studioNameByChatID[chat.id] ?? ""
        let haystack = [chat.title, chat.project ?? "", studio, chat.worktreeBranch ?? "", chat.subtitle ?? ""] + (chat.tags ?? [])
        return haystack.contains { $0.localizedCaseInsensitiveContains(needle) }
    }

    private func familyRootID(of entry: MobileActivityEntry) -> UUID {
        MobileActivityGroup.parent(of: entry, in: chats)?.id ?? entry.chat.id
    }

    var body: some View {
        let replies = replies
        let working = working
        let workingEntries = working.map { entry($0, reply: nil) }
        let workingRoots = Set(workingEntries.map(familyRootID(of:)))
        let workingChatIDs = Set(working.map(\.id))
        let replyEntries = replies
            .filter { !dedicated || (!workingChatIDs.contains($0.chatID) && summary($0.chatID).map { !workingRoots.contains(familyRootID(of: entry($0, reply: nil))) } ?? true) }
            .compactMap { reply in summary(reply.chatID).map { entry($0, reply: reply) } }
        let activeAndReplyRoots = workingRoots.union(replyEntries.map(familyRootID(of:)))
        let activeAndReplyIDs = workingChatIDs.union(replyEntries.map(\.chat.id))
        let queuedEntries = queuedReady
            .filter { !activeAndReplyIDs.contains($0.id) && !activeAndReplyRoots.contains(familyRootID(of: entry($0, reply: nil))) }
            .map { entry($0, reply: nil) }
        let entries = workingEntries + replyEntries + queuedEntries
        let activeFamilyIDs = Set(entries.map(\.chat.id))
            .union(entries.compactMap { MobileActivityGroup.parent(of: $0, in: chats)?.id })
        let agents = agentItems
        let agentSessionIDs = Set(agents.map(\.sessionID))
        let pinned: [Companion.ChatSummary] = dedicated ? chats.filter {
            $0.pinnedRank != nil
                && !isAgentSession($0)
                && !activeFamilyIDs.contains($0.id)
                && matches($0)
        }.sorted { ($0.pinnedRank ?? 0) < ($1.pinnedRank ?? 0) } : []
        let chatterbox = dedicated ? chatterboxFamily : nil
        let chatterboxIDs: Set<UUID> = chatterbox.map { Set([$0.root.id] + $0.children.map(\.id)) } ?? []
        let excludedFromRecent = activeFamilyIDs.union(pinned.map(\.id)).union(agentSessionIDs).union(chatterboxIDs)
        let recentChats = dedicated ? MobileSeenReplies.shared.recent(
            in: chats.filter { !isAgentSession($0) && matches($0) },
            excluding: excludedFromRecent
        ) : []
        // How hard the Mac is working, when it's under pressure (MobilePressure.swift).
        let pressure = store.chatList?.pressure.flatMap { $0.isOK ? nil : $0 }
        Group {
            if dedicated {
                dedicatedContent(
                    agents: agents,
                    workingEntries: workingEntries,
                    replyEntries: replyEntries,
                    queuedEntries: queuedEntries,
                    chatterbox: chatterbox,
                    pinned: pinned,
                    recent: recentChats,
                    pressure: pressure
                )
            } else if !entries.isEmpty || pressure != nil {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 10) {
                        if dedicated {
                            Text("\(working.count) active · \(replies.count) new")
                                .font(.subheadline).foregroundStyle(.secondary)
                            Spacer()
                        } else {
                        Button { withAnimation(.easeOut(duration: 0.2)) { expanded.toggle() } } label: {
                            HStack(spacing: 6) {
                                Text("ACTIVITY")
                                Image(systemName: "chevron.right").font(.caption2.weight(.bold))
                                    .rotationEffect(.degrees(expanded ? 90 : 0))
                                Spacer()
                                // Cached while the Mac can't be reached: as last seen, not live.
                                if !working.isEmpty { Text(store.isStale ? "\(working.count) last seen working" : "\(working.count) working") }
                                if !replies.isEmpty { Text("\(replies.count) new").foregroundStyle(.blue) }
                            }
                            .font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
                            .textCase(nil).padding(.horizontal, headingInset).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Activity, \(replies.count) new replies, \(working.count) \(store.isStale ? "last seen working" : "working")")
                        .accessibilityValue(expanded ? "Expanded" : "Collapsed")
                        }
                        if let pressure {
                            Button { showingPressure = true } label: { MobilePressurePill(pressure: pressure, stale: store.isStale) }
                                .buttonStyle(.plain)
                                .padding(.trailing, headingInset)
                                .accessibilityLabel("\(pressure.label)\(store.isStale ? ", last seen" : ""). Show readings")
                                .accessibilityIdentifier("mac-pressure")
                        }
                    }
                    if (dedicated || expanded) && !entries.isEmpty {
                        TimelineView(.periodic(from: .now, by: 60)) { context in
                            MobileActivityRows(entries: entries, busy: busy, now: context.date, stale: store.isStale, open: open, rename: rename, dismiss: dismiss,
                                               archive: { manage($0, deleting: false) }, delete: { manage($0, deleting: true) })
                                .fixedSize(horizontal: false, vertical: true)
                                .clipShape(RoundedRectangle(cornerRadius: 12))
                        }
                    }
                }
            } else if dedicated {
                ContentUnavailableView(query.isEmpty ? "All caught up" : "No matching activity", systemImage: "checkmark.circle",
                                       description: Text(query.isEmpty ? "Working sessions, requests for you and new replies appear here." : "Try another session name or tag."))
                    .accessibilityIdentifier("activity-empty")
            }
        }
        .onChange(of: chats, initial: true) { _, chats in MobileActivityDismissals.shared.reconcile(chats) }
        .task {
            if store.latestDesk == nil { _ = try? await store.desk() }
        }
        .sheet(isPresented: $showingPressure) {
            if let pressure = store.chatList?.pressure { MobilePressureSheet(pressure: pressure) }
        }
        .alert(pending?.deleting == true ? "Delete this session?" : "Archive this working session?",
               isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }), presenting: pending) { action in
            Button(action.deleting ? "Delete Session" : "Archive and Stop Reply", role: .destructive) { perform(action) }
            Button("Cancel", role: .cancel) { pending = nil }
        } message: { action in
            Text(action.deleting
                 ? "Deletes \"\(action.chat.title)\" and its conversation history from Chatterbox and stops any reply. Project and Studio files stay in their folders."
                 : "Archives \"\(action.chat.title)\" and stops its current reply. You can restore the session from Archive on your Mac.")
        }
        .alert("Couldn't update session", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button("OK", role: .cancel) { problem = nil }
        } message: { Text(problem ?? "") }
    }

    /// Responsive columns for the Agents circle grid, matching Mac Activity (3 to 5 per row).
    private static func agentGrid(width: CGFloat, spacing: CGFloat = 10) -> (columns: Int, cell: CGFloat) {
        guard width > 0 else { return (3, 58) }
        let fit = Int((width + spacing) / (60 + spacing))
        let columns = min(5, max(3, fit))
        return (columns, (width - spacing * CGFloat(columns - 1)) / CGFloat(columns))
    }

    private func agentsSection(_ items: [ActivityAgentItem]) -> some View {
        let grid = Self.agentGrid(width: max(0, agentsWidth - 3))
        let columns = Array(repeating: GridItem(.fixed(grid.cell), spacing: 10, alignment: .topLeading), count: grid.columns)
        return VStack(alignment: .leading, spacing: 10) {
            sectionHeader(title: "Agents", count: items.count)
            LazyVGrid(columns: columns, alignment: .leading, spacing: 12) {
                ForEach(items) { item in
                    agentCircle(item, size: grid.cell)
                }
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { agentsWidth = $0 }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("activity-agents-section")
    }

    private func agentCircle(_ item: ActivityAgentItem, size: CGFloat) -> some View {
        let avatar = max(36, size - 8)
        let chat = item.chat
        let backend = chat?.displayBackend ?? item.agent?.backend ?? "claude"
        let modelColor = MobileConversationStyle.accent(for: backend)
        let running = !store.isStale && (chat?.isRunning == true || item.agent?.isRunning == true)
        let waiting = chat?.isWaitingOnYou == true
        let unread = activity.contains { $0.chatID == item.sessionID && MobileSeenReplies.shared.isNew($0) }
        let hasQueued = (chat?.queuedCount ?? 0) > 0
        return Button {
            if let chat {
                open(chat)
            } else {
                let placeholder = Companion.ChatSummary(
                    id: item.sessionID,
                    title: item.name,
                    backend: item.agent?.backend ?? "claude",
                    isRunning: running,
                    isWaitingOnYou: waiting,
                    updatedAt: Date(),
                    agentID: item.agent?.id
                )
                open(placeholder)
            }
        } label: {
            ZStack(alignment: .bottomTrailing) {
                Group {
                    if let agent = item.agent {
                        MobileAgentAvatar(agent: agent, size: avatar)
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
                .overlay(Circle().strokeBorder(modelColor.opacity(0.85), lineWidth: 2.25))
                .contentShape(Circle())

                if waiting {
                    Circle()
                        .fill(Color.attention)
                        .frame(width: 16, height: 16)
                        .overlay {
                            Image(systemName: "exclamationmark")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(.white)
                        }
                        .overlay(Circle().stroke(Color(uiColor: .systemBackground), lineWidth: 2))
                } else if running {
                    Circle()
                        .fill(Color(uiColor: .secondarySystemGroupedBackground))
                        .frame(width: 17, height: 17)
                        .overlay { ProgressView().scaleEffect(0.55).tint(modelColor) }
                        .overlay(Circle().stroke(Color(uiColor: .systemBackground), lineWidth: 1.5))
                } else if unread {
                    Circle()
                        .fill(Color.blue)
                        .frame(width: 11, height: 11)
                        .overlay(Circle().stroke(Color(uiColor: .systemBackground), lineWidth: 2))
                } else if hasQueued {
                    Circle()
                        .fill(Color.blue.opacity(0.85))
                        .frame(width: 11, height: 11)
                        .overlay(Circle().stroke(Color(uiColor: .systemBackground), lineWidth: 2))
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(item.name)
        .accessibilityIdentifier("activity-agent-\(item.id.uuidString)")
        .contextMenu {
            if unread {
                Button { markRead(item.sessionID) } label: { Label("Mark as Read", systemImage: "checkmark.circle") }
            }
            if let agent = item.agent {
                Button {
                    Task { _ = try? await store.runDeskAgent(agent.id) }
                } label: {
                    Label("Check Now", systemImage: "arrow.clockwise")
                }
                .disabled(running)
            }
            if let chat {
                Button { togglePin(chat) } label: {
                    Label(chat.pinnedRank == nil ? "Pin to Top" : "Unpin", systemImage: chat.pinnedRank == nil ? "pin" : "pin.slash")
                }
                Button { rename(chat) } label: { Label("Rename", systemImage: "pencil") }
            }
        }
    }

    private func sectionHeader(
        title: String,
        count: Int,
        dotColor: Color? = nil,
        spinning: Bool = false,
        icon: String? = nil,
        iconColor: Color = .secondary,
        trailingAction: (label: String, id: String, action: () -> Void)? = nil
    ) -> some View {
        HStack(spacing: 6) {
            if spinning {
                ProgressView().scaleEffect(0.65).frame(width: 12, height: 12)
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
                Button(trailingAction.label, action: trailingAction.action)
                    .buttonStyle(.plain)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.blue)
                    .accessibilityIdentifier(trailingAction.id)
            }
        }
    }

    private var cardColumns: [GridItem] {
        typeSize.isAccessibilitySize
            ? [GridItem(.flexible())]
            : [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)]
    }

    @ViewBuilder
    private func cardGrid(for entries: [MobileActivityEntry]) -> some View {
        LazyVGrid(columns: cardColumns, alignment: .leading, spacing: 10) {
            ForEach(MobileActivityGroup.segments(entries, chats: chats)) { segment in
                switch segment {
                case .grid(let run):
                    ForEach(run) { entry in expandedEntry(entry, card: true) }
                case .family(let parent, let head, let children):
                    familyCard(parent, head: head, children: children)
                }
            }
        }
    }

    @ViewBuilder
    private func listRows(for entries: [MobileActivityEntry]) -> some View {
        ForEach(MobileActivityGroup.flattened(entries, chats: chats)) { row in
            let entry = row.entry
            VStack(alignment: .leading, spacing: 6) {
                if row.plain { ChatRow(chat: entry.chat) { open(entry.chat) } }
                else { expandedEntry(entry, card: false) }
                if !row.quests.isEmpty { questIcons(row.quests).padding(.leading, 26) }
            }
            .padding(.vertical, 8)
            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                Button { dismiss(entry) } label: { Label("Dismiss", systemImage: "checkmark") }.tint(.blue)
            }
            .swipeActions(edge: .leading, allowsFullSwipe: false) {
                Button { manage(entry.chat, deleting: false) } label: { Label("Archive", systemImage: "archivebox") }.tint(.orange)
                Button(role: .destructive) { manage(entry.chat, deleting: true) } label: { Label("Delete", systemImage: "trash") }
            }
        }
    }

    /// Chatterbox itself (the only remaining standalone project) and its sidechats, work threads,
    /// and worktrees, living under Activity now that the dedicated Projects tab is retired.
    private var chatterboxFamily: (root: Companion.ChatSummary, children: [Companion.ChatSummary])? {
        let projectChats: [Companion.ChatSummary] = (store.chatList?.groups ?? [])
            .filter { $0.kind == .projects }
            .flatMap(\.chats)
        let roots = projectChats.filter { chat in
            chat.workOf == nil && chat.sidechatOf == nil && chat.sidequestOf == nil && chat.worktreeBranch == nil && chat.worktreeOf == nil
        }
        let preferred = roots.first { chat in
            let byProject = chat.project?.caseInsensitiveCompare("Chatterbox") == .orderedSame
            let byTitle = chat.title.caseInsensitiveCompare("Chatterbox") == .orderedSame
            return byProject || byTitle
        }
        guard let root = preferred ?? roots.first else { return nil }
        var seen = Set<UUID>([root.id])
        let directKids = chats.filter { chat in
            guard chat.id != root.id else { return false }
            return chat.sidechatOf == root.id || chat.sidequestOf == root.id || chat.workOf == root.id || chat.worktreeOf == root.id
        }
        var branchIDs = Set<UUID>()
        for kid in directKids where kid.worktreeOf == root.id || kid.worktreeBranch != nil {
            branchIDs.insert(kid.id)
        }
        let grandKids = chats.filter { chat in
            guard let parent = chat.sidechatOf ?? chat.sidequestOf ?? chat.workOf else { return false }
            return branchIDs.contains(parent)
        }
        let allKids = (directKids + grandKids)
            .filter { seen.insert($0.id).inserted }
            .sorted { a, b in
                if a.isWaitingOnYou != b.isWaitingOnYou { return a.isWaitingOnYou }
                if a.isRunning != b.isRunning { return a.isRunning }
                return a.updatedAt > b.updatedAt
            }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            let matchingKids = allKids.filter { matches($0) }
            if !matches(root) && matchingKids.isEmpty { return nil }
            return (root, matchingKids.isEmpty ? allKids : matchingKids)
        }
        return (root, allKids)
    }

    /// The dedicated Activity page mirrors Mac's Activity sidebar: Agents circle grid at top,
    /// then separated Working, New replies (+ Mark read), Queued, Chatterbox, Pinned, and cross-device Recent.
    @ViewBuilder
    private func dedicatedContent(
        agents: [ActivityAgentItem],
        workingEntries: [MobileActivityEntry],
        replyEntries: [MobileActivityEntry],
        queuedEntries: [MobileActivityEntry],
        chatterbox: (root: Companion.ChatSummary, children: [Companion.ChatSummary])?,
        pinned: [Companion.ChatSummary],
        recent: [Companion.ChatSummary],
        pressure: Companion.Pressure?
    ) -> some View {
        let workingCount = MobileActivityGroup.flattened(workingEntries, chats: chats).count
        let replyCount = MobileActivityGroup.flattened(replyEntries, chats: chats).count
        let queuedCount = MobileActivityGroup.flattened(queuedEntries, chats: chats).count
        let activeCount = workingCount + replyCount + queuedCount
        let hasAnything = !agents.isEmpty || activeCount > 0 || chatterbox != nil || !pinned.isEmpty || !recent.isEmpty
        if !hasAnything {
            VStack(alignment: .leading, spacing: 16) {
                pressureRow(pressure).padding(.horizontal, 16)
                if let listSearchField { listSearchField.padding(.horizontal, 16) }
                dedicatedHeader(workingCount: workingCount, replyCount: replyCount, pressure: pressure).padding(.horizontal, 16)
                ContentUnavailableView(query.isEmpty ? "All caught up" : "No matching activity", systemImage: "checkmark.circle",
                    description: Text(query.isEmpty ? "Working sessions, requests for you and new replies appear here." : "Try another session name, Studio, or tag."))
                    .accessibilityIdentifier("activity-empty")
            }
        } else if cards {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    pressureRow(pressure)
                    if let listSearchField { listSearchField }
                    dedicatedHeader(workingCount: workingCount, replyCount: replyCount, pressure: pressure)

                    if !agents.isEmpty {
                        agentsSection(agents)
                        if activeCount > 0 || !pinned.isEmpty || !recent.isEmpty {
                            Divider().opacity(0.45)
                        }
                    }

                    if activeCount == 0 {
                        HStack(spacing: 7) {
                            Image(systemName: "checkmark.circle.fill").font(.caption).foregroundStyle(.green)
                            Text(query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "All caught up" : "No active matches")
                                .font(.caption.weight(.medium)).foregroundStyle(.secondary)
                            Spacer(minLength: 0)
                        }
                    } else {
                        VStack(alignment: .leading, spacing: 16) {
                            if !workingEntries.isEmpty {
                                VStack(alignment: .leading, spacing: 8) {
                                    sectionHeader(title: "Working", count: workingCount, spinning: !store.isStale, icon: store.isStale ? "clock" : nil)
                                    cardGrid(for: workingEntries)
                                }
                            }
                            if !replyEntries.isEmpty {
                                VStack(alignment: .leading, spacing: 8) {
                                    sectionHeader(
                                        title: "New replies",
                                        count: replyCount,
                                        dotColor: .blue,
                                        trailingAction: ("Mark read", "activity-mark-all-read", { markAllRead(replyEntries) })
                                    )
                                    cardGrid(for: replyEntries)
                                }
                            }
                            if !queuedEntries.isEmpty {
                                VStack(alignment: .leading, spacing: 8) {
                                    sectionHeader(title: "Queued", count: queuedCount, icon: "clock", iconColor: .blue)
                                    cardGrid(for: queuedEntries)
                                }
                            }
                        }
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("activity-cards")
                    }

                    if let chatterbox {
                        if activeCount > 0 { Divider().opacity(0.45) }
                        chatterboxCardSection(root: chatterbox.root, children: chatterbox.children)
                    }

                    if !pinned.isEmpty {
                        if activeCount > 0 || chatterbox != nil { Divider().opacity(0.45) }
                        VStack(alignment: .leading, spacing: 8) {
                            sectionHeader(title: "Pinned", count: pinned.count, icon: "pin.fill", iconColor: .orange)
                            LazyVGrid(columns: cardColumns, alignment: .leading, spacing: 10) {
                                ForEach(pinned) { chat in secondaryThread(chat, card: true, idPrefix: "activity-pinned-") }
                            }
                            .accessibilityIdentifier("activity-pinned-cards")
                        }
                    }

                    if !recent.isEmpty {
                        if activeCount > 0 || !pinned.isEmpty { Divider().opacity(0.45) }
                        VStack(alignment: .leading, spacing: 8) {
                            sectionHeader(title: "Recent", count: recent.count, dotColor: .secondary.opacity(0.45))
                            LazyVGrid(columns: cardColumns, alignment: .leading, spacing: 10) {
                                ForEach(recent) { chat in secondaryThread(chat, card: true, idPrefix: "activity-recent-") }
                            }
                            .accessibilityIdentifier("activity-recent-cards")
                        }
                    }
                }
                .padding(16)
            }
        } else {
            List {
                if pressure != nil || listSearchField != nil || (sizeClass == .regular && listSearchField != nil) || !agents.isEmpty || activeCount == 0 {
                    Section {
                        if !agents.isEmpty {
                            agentsSection(agents)
                                .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))
                                .listRowBackground(Color.clear)
                        }
                        if activeCount == 0 {
                            HStack(spacing: 7) {
                                Image(systemName: "checkmark.circle.fill").font(.caption).foregroundStyle(.green)
                                Text(query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "All caught up" : "No active matches")
                                    .font(.caption.weight(.medium)).foregroundStyle(.secondary)
                            }
                        }
                    } header: {
                        VStack(alignment: .leading, spacing: 10) {
                            pressureRow(pressure)
                            if let listSearchField { listSearchField }
                            dedicatedHeader(workingCount: workingCount, replyCount: replyCount, pressure: pressure)
                        }
                        .textCase(nil)
                    }
                }

                if !workingEntries.isEmpty {
                    Section {
                        listRows(for: workingEntries)
                    } header: {
                        sectionHeader(title: "Working", count: workingCount, spinning: !store.isStale, icon: store.isStale ? "clock" : nil)
                            .textCase(nil)
                    }
                }

                if !replyEntries.isEmpty {
                    Section {
                        listRows(for: replyEntries)
                    } header: {
                        sectionHeader(
                            title: "New replies",
                            count: replyCount,
                            dotColor: .blue,
                            trailingAction: ("Mark read", "activity-mark-all-read", { markAllRead(replyEntries) })
                        )
                        .textCase(nil)
                    }
                }

                if !queuedEntries.isEmpty {
                    Section {
                        listRows(for: queuedEntries)
                    } header: {
                        sectionHeader(title: "Queued", count: queuedCount, icon: "clock", iconColor: .blue)
                            .textCase(nil)
                    }
                }

                if let chatterbox {
                    Section {
                        chatterboxListRows(root: chatterbox.root, children: chatterbox.children)
                    } header: {
                        sectionHeader(title: "Chatterbox", count: chatterbox.children.count + 1, icon: "sparkle", iconColor: .accentColor)
                            .textCase(nil)
                    }
                }

                if !pinned.isEmpty {
                    Section {
                        ForEach(pinned) { chat in
                            secondaryThread(chat, card: false, idPrefix: "activity-pinned-").padding(.vertical, 8)
                                .swipeActions(edge: .leading, allowsFullSwipe: false) {
                                    Button { manage(chat, deleting: false) } label: { Label("Archive", systemImage: "archivebox") }.tint(.orange)
                                    Button(role: .destructive) { manage(chat, deleting: true) } label: { Label("Delete", systemImage: "trash") }
                                }
                        }
                    } header: {
                        sectionHeader(title: "Pinned", count: pinned.count, icon: "pin.fill", iconColor: .orange)
                            .textCase(nil)
                    }
                }

                if !recent.isEmpty {
                    Section {
                        ForEach(recent) { chat in
                            secondaryThread(chat, card: false, idPrefix: "activity-recent-").padding(.vertical, 8)
                                .swipeActions(edge: .leading, allowsFullSwipe: false) {
                                    Button { manage(chat, deleting: false) } label: { Label("Archive", systemImage: "archivebox") }.tint(.orange)
                                    Button(role: .destructive) { manage(chat, deleting: true) } label: { Label("Delete", systemImage: "trash") }
                                }
                        }
                    } header: {
                        sectionHeader(title: "Recent", count: recent.count, dotColor: .secondary.opacity(0.45))
                            .textCase(nil)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .accessibilityIdentifier("activity-list")
        }
    }

    @ViewBuilder
    private func chatterboxCardSection(root: Companion.ChatSummary, children: [Companion.ChatSummary]) -> some View {
        let family = [root] + children
        let anyWorking = !store.isStale && family.contains(where: \.isRunning)
        let anyWaiting = family.contains(where: \.isWaitingOnYou)
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Button { open(root) } label: {
                    HStack(spacing: 9) {
                        chatterboxStatusMark(waiting: anyWaiting, working: anyWorking)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(root.title)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Spacer(minLength: 4)
                                Text(Self.shortRelativeFormatter.localizedString(for: root.updatedAt, relativeTo: Date()))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            if let subtitle = root.subtitle, !subtitle.isEmpty {
                                Text(subtitle)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if !children.isEmpty {
                    Button {
                        withAnimation(.smooth(duration: 0.2)) { chatterboxExpanded.toggle() }
                    } label: {
                        HStack(spacing: 4) {
                            Text("\(children.count)")
                                .font(.caption2.weight(.semibold).monospacedDigit())
                            Image(systemName: chatterboxExpanded ? "chevron.up" : "chevron.down")
                                .font(.system(size: 10, weight: .bold))
                        }
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8).padding(.vertical, 5)
                        .background(Capsule().fill(Color(uiColor: .tertiarySystemFill)))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(chatterboxExpanded ? "Collapse Chatterbox threads" : "Expand \(children.count) Chatterbox threads")
                }
            }
            .padding(12)

            if chatterboxExpanded && !children.isEmpty {
                Divider().padding(.horizontal, 12)
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(children) { child in
                        chatterboxChildButton(child)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
            }
        }
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: shape)
        .overlay(shape.strokeBorder(anyWaiting ? Color.attention.opacity(0.65) : Color.primary.opacity(0.08), lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("activity-chatterbox-card")
    }

    @ViewBuilder
    private func chatterboxListRows(root: Companion.ChatSummary, children: [Companion.ChatSummary]) -> some View {
        let family = [root] + children
        let anyWorking = !store.isStale && family.contains(where: \.isRunning)
        let anyWaiting = family.contains(where: \.isWaitingOnYou)
        HStack(spacing: 10) {
            Button { open(root) } label: {
                HStack(spacing: 9) {
                    chatterboxStatusMark(waiting: anyWaiting, working: anyWorking)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(root.title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        if let subtitle = root.subtitle, !subtitle.isEmpty {
                            Text(subtitle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if !children.isEmpty {
                Button {
                    withAnimation(.smooth(duration: 0.2)) { chatterboxExpanded.toggle() }
                } label: {
                    HStack(spacing: 4) {
                        Text("\(children.count)")
                            .font(.caption2.weight(.semibold).monospacedDigit())
                        Image(systemName: chatterboxExpanded ? "chevron.up" : "chevron.down")
                            .font(.system(size: 10, weight: .bold))
                    }
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8).padding(.vertical, 5)
                    .background(Capsule().fill(Color(uiColor: .tertiarySystemFill)))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(chatterboxExpanded ? "Collapse Chatterbox threads" : "Expand \(children.count) Chatterbox threads")
            }
        }
        .padding(.vertical, 4)
        .accessibilityIdentifier("activity-chatterbox-row")

        if chatterboxExpanded {
            ForEach(children) { child in
                chatterboxChildButton(child)
                    .padding(.leading, 8)
            }
        }
    }

    private func chatterboxChildButton(_ child: Companion.ChatSummary) -> some View {
        let glyph = child.worktreeBranch != nil ? "arrow.triangle.branch"
            : child.workOf != nil ? "arrow.turn.down.right"
            : child.sidequestOf != nil ? "point.topleft.down.to.point.bottomright.curvepath"
            : "bubble.left.and.bubble.right"
        let badge: String? = child.workOf != nil ? "Work" : child.sidechatOf != nil ? "Temp" : child.worktreeBranch != nil ? "Branch" : nil
        return Button { open(child) } label: {
            HStack(spacing: 8) {
                Image(systemName: glyph)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 14)
                if child.isWaitingOnYou {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.caption2)
                        .foregroundStyle(Color.attention)
                } else if !store.isStale && child.isRunning {
                    ProgressView().controlSize(.mini)
                }
                Text(child.title)
                    .font(.subheadline)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if let badge {
                    Text(badge)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func chatterboxStatusMark(waiting: Bool, working: Bool) -> some View {
        if waiting {
            Image(systemName: "exclamationmark.circle.fill")
                .font(.subheadline)
                .foregroundStyle(Color.attention)
        } else if working {
            ProgressView().controlSize(.small)
        } else {
            Circle().fill(Color.green.opacity(0.85)).frame(width: 8, height: 8)
        }
    }

    /// A session with the sidequests and Sidechats in Activity: one card the width of the page,
    /// the session on top (its own activity, or just its name when only they have some) and
    /// each of them a small icon under it.
    /// A child waiting or working counts for the family; waiting-on-you always wins over the spinner.
    fileprivate static func familyShown(_ parent: Companion.ChatSummary, _ children: [MobileActivityEntry], stale: Bool) -> Companion.ChatSummary {
        var shown = parent
        if children.contains(where: { $0.reply == nil && $0.chat.isWaitingOnYou }) { shown.isWaitingOnYou = true }
        if !stale, children.contains(where: { $0.chat.isRunning }) { shown.isRunning = true }
        return shown
    }

    private func familyCard(_ parent: Companion.ChatSummary, head: MobileActivityEntry?, children: [MobileActivityEntry]) -> some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        let childWaiting = children.contains(where: { $0.reply == nil && $0.chat.isWaitingOnYou })
        let shownHead: MobileActivityEntry? = head.map { entry in
            var copy = entry
            if childWaiting { copy.chat.isWaitingOnYou = true }
            return copy
        }
        let subagents = (shownHead?.chat.activeSubagents ?? parent.activeSubagents) ?? []
        let subagentBackend = shownHead?.chat.displayBackend ?? parent.displayBackend
        return VStack(alignment: .leading, spacing: 0) {
            if let shownHead {
                expandedEntry(shownHead, card: true, embedded: true)
            } else {
                ChatCard(chat: Self.familyShown(parent, children, stale: store.isStale), embedded: true) { open(parent) }
            }
            if !subagents.isEmpty {
                MobileSubagentPills(tasks: subagents, backend: subagentBackend, stale: store.isStale)
                    .padding(.horizontal, 9)
                    .padding(.bottom, 5)
            }
            questIcons(children, fullWidth: true).padding(.horizontal, 9)
        }
        .padding(.bottom, 9)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(shape.fill(Color(uiColor: .secondarySystemGroupedBackground)))
        .overlay(shape.strokeBorder(Color.primary.opacity(0.06), lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("activity-family-\(parent.id.uuidString)")
    }

    /// A session's sidequests and Sidechats with activity, as compact rows (full-width inside cards)
    /// with a smaller icon and the sidequest's title. Tapping one shows details, with Open.
    private func questIcons(_ entries: [MobileActivityEntry], fullWidth: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(entries) { entry in
                MobileQuestIcon(entry: entry, stale: store.isStale, fullWidth: fullWidth, open: { open(entry.chat) },
                                dismiss: { dismiss(entry) },
                                archive: { manage(entry.chat, deleting: false) },
                                delete: { manage(entry.chat, deleting: true) })
                    .disabled(busy.contains(entry.chat.id))
            }
        }
    }

    private func secondaryThread(_ chat: Companion.ChatSummary, card: Bool, idPrefix: String) -> some View {
        var display = chat
        if store.isStale { display.isRunning = false }
        let children = MobileActivityGroup.allChildren(of: chat.id, in: chats)
        return Group {
            if card {
                if children.isEmpty {
                    ChatCard(chat: display) { open(chat) }
                } else {
                    let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
                    VStack(alignment: .leading, spacing: 0) {
                        ChatCard(chat: display, embedded: true) { open(chat) }
                        if let subagents = display.activeSubagents, !subagents.isEmpty {
                            MobileSubagentPills(tasks: subagents, backend: display.displayBackend, stale: store.isStale)
                                .padding(.horizontal, 9)
                                .padding(.bottom, 5)
                        }
                        MobileSidequestIcons(quests: children, fullWidth: true, open: open).padding(.horizontal, 9)
                    }
                    .padding(.bottom, 9)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .background(shape.fill(Color(uiColor: .secondarySystemGroupedBackground)))
                    .overlay(shape.strokeBorder(Color.primary.opacity(0.06), lineWidth: 1))
                    .accessibilityElement(children: .contain)
                }
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    ChatRow(chat: display) { open(chat) }
                    if !children.isEmpty { MobileSidequestIcons(quests: children, open: open).padding(.leading, 26) }
                }
            }
        }
        .accessibilityIdentifier(idPrefix + chat.id.uuidString)
        .contextMenu {
            Button { togglePin(chat) } label: {
                Label(chat.pinnedRank == nil ? "Pin to Top" : "Unpin", systemImage: chat.pinnedRank == nil ? "pin" : "pin.slash")
            }
            Button { rename(chat) } label: { Label("Rename", systemImage: "pencil") }
            Button { manage(chat, deleting: false) } label: { Label("Archive", systemImage: "archivebox") }
            Button(role: .destructive) { manage(chat, deleting: true) } label: { Label("Delete", systemImage: "trash") }
        }
        .disabled(busy.contains(chat.id))
    }

    /// The Mac's pressure, when it's under some: a warning pill on its own row, above search.
    @ViewBuilder private func pressureRow(_ pressure: Companion.Pressure?) -> some View {
        if let pressure {
            Button { showingPressure = true } label: { MobilePressurePill(pressure: pressure, stale: store.isStale) }
                .buttonStyle(.plain)
                .accessibilityLabel("\(pressure.label)\(store.isStale ? ", last seen" : ""). Show readings")
                .accessibilityIdentifier("mac-pressure")
        }
    }

    private func dedicatedHeader(workingCount: Int, replyCount: Int, pressure: Companion.Pressure?) -> some View {
        HStack(spacing: 10) {
            Text("\(workingCount) active · \(replyCount) new").font(.subheadline).foregroundStyle(.secondary)
            Spacer(minLength: 0)
            // The open Duo: list or cards here, not in the ⋯ menu (Shelby, 2026-11-20).
            if sizeClass == .regular, listSearchField != nil { ListLayoutToggle(cards: $cardsSetting) }
        }
    }

    private func expandedEntry(_ entry: MobileActivityEntry, card: Bool, embedded: Bool = false) -> some View {
        var display = entry.chat
        if let source = entry.source { display.project = source }
        if let needs = entry.needsYouIn {
            display.isWaitingOnYou = true
            display.subtitle = "Needs you in " + needs + (entry.subtitle.map { " · " + $0 } ?? "")
        }
        if store.isStale { display.isRunning = false }
        let needsYou = entry.needsYouIn != nil || (entry.reply == nil && entry.chat.isWaitingOnYou)
        let isWorking = entry.reply == nil && !needsYou && entry.chat.isRunning
        let hasQueued = (entry.chat.queuedCount ?? 0) > 0
        let state = needsYou ? "Needs you"
            : entry.reply != nil ? "New reply"
            : isWorking ? (store.isStale ? "Last seen working" : "Working")
            : hasQueued ? "Queued"
            : "Ready"
        let label = state + ": " + (entry.reply != nil ? entry.chat.title : entry.title)
        return TimelineView(.periodic(from: .now, by: 60)) { context in
            let relative = entry.reply.map { Self.shortRelativeFormatter.localizedString(for: $0.endedAt, relativeTo: context.date) }
            let rowStatus = relative ?? state
            let accessibilityStatus = relative.map { state + " · " + $0 } ?? state
            let cardStatus: String? = if let needs = entry.needsYouIn {
                "Needs you in \(needs)"
            } else if needsYou {
                "Needs you"
            } else if isWorking, store.isStale {
                "Last seen working"
            } else {
                nil
            }
            Group {
                if card {
                    ChatCard(chat: display, isNew: entry.reply != nil, status: cardStatus, embedded: embedded) { open(entry.chat) }
                } else {
                    ChatRow(chat: display, status: rowStatus, isNew: entry.reply != nil) { open(entry.chat) }
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(label)
            .accessibilityValue([entry.subtitle, accessibilityStatus].compactMap { $0 }.joined(separator: ", "))
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { open(entry.chat) }
            .accessibilityAction(named: "Dismiss from Activity") { dismiss(entry) }
            .accessibilityAction(named: "Rename Session") { rename(entry.chat) }
            .accessibilityAction(named: "Archive Session") { manage(entry.chat, deleting: false) }
            .accessibilityAction(named: "Delete Session") { manage(entry.chat, deleting: true) }
            .contextMenu {
                if entry.reply != nil {
                    Button { markRead(entry.chat.id) } label: { Label("Mark as Read", systemImage: "checkmark.circle") }
                }
                Button { dismiss(entry) } label: { Label("Dismiss from Activity", systemImage: "eye.slash") }
                Divider()
                Button { togglePin(entry.chat) } label: {
                    Label(entry.chat.pinnedRank == nil ? "Pin to Top" : "Unpin", systemImage: entry.chat.pinnedRank == nil ? "pin" : "pin.slash")
                }
                Button { rename(entry.chat) } label: { Label("Rename", systemImage: "pencil") }
                Button { manage(entry.chat, deleting: false) } label: { Label("Archive", systemImage: "archivebox") }
                Button(role: .destructive) { manage(entry.chat, deleting: true) } label: { Label("Delete", systemImage: "trash") }
            }
            .disabled(busy.contains(entry.chat.id))
        }
    }

    private func markRead(_ chatID: UUID) {
        MobileSeenReplies.shared.markSeen(chatID)
        store.markSeen(chatID)
    }

    private func markAllRead(_ replyEntries: [MobileActivityEntry]) {
        for entry in replyEntries {
            markRead(entry.chat.id)
        }
    }

    private func togglePin(_ chat: Companion.ChatSummary) {
        guard busy.insert(chat.id).inserted else { return }
        let next = chat.pinnedRank == nil
        Task { @MainActor in
            defer { busy.remove(chat.id) }
            do {
                _ = try await store.setPinned(chat.id, next)
                await store.loadChats()
            } catch { problem = error.localizedDescription }
        }
    }

    private func entry(_ chat: Companion.ChatSummary, reply: Companion.TurnCompletion?) -> MobileActivityEntry {
        let parent = chat.sidequestOf.flatMap { parentID in chats.first { $0.id == parentID } }
        return MobileActivityEntry(chat: chat, reply: reply, source: parent.map { $0.project ?? $0.title })
    }

    private func dismiss(_ entry: MobileActivityEntry) {
        MobileActivityDismissals.shared.dismiss(entry.chat, reply: entry.reply, activity: activity)
    }

    private func manage(_ chat: Companion.ChatSummary, deleting: Bool) {
        let action = ManagementAction(chat: chat, deleting: deleting)
        if deleting || chat.isRunning { pending = action }
        else { perform(action) }
    }

    private func perform(_ action: ManagementAction) {
        guard busy.insert(action.chat.id).inserted else { return }
        Task { @MainActor in
            defer { busy.remove(action.chat.id) }
            do {
                if action.deleting { try await store.deleteChat(action.chat.id) }
                else { _ = try await store.setArchived(true, chat: action.chat.id) }
                await store.loadChats()
            } catch { problem = error.localizedDescription }
        }
    }
}

/// Activity's entries with each sidequest's and Sidechat's under the session that started it
/// (when that session is still listed), as the lists nest them.
private enum MobileActivityGroup: Identifiable {
    case grid([MobileActivityEntry])
    case family(Companion.ChatSummary, head: MobileActivityEntry?, children: [MobileActivityEntry])

    var id: String {
        switch self {
        case .grid(let run): "grid:" + (run.first?.id ?? "")
        case .family(let parent, _, _): "family:" + parent.id.uuidString
        }
    }

    /// The top-level session an entry sits under: worktrees, work threads, sidequests, and
    /// Sidechats (walking up so a worktree's child also folds into the project card).
    static func parent(of entry: MobileActivityEntry, in chats: [Companion.ChatSummary]) -> Companion.ChatSummary? {
        guard entry.needsYouIn == nil else { return nil }
        let byID = Dictionary(chats.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        guard var id = entry.chat.nestedParentID, id != entry.chat.id, byID[id] != nil else { return nil }
        var seen: Set<UUID> = [entry.chat.id, id]
        while let next = byID[id]?.nestedParentID, byID[next] != nil, seen.insert(next).inserted {
            id = next
        }
        return byID[id]
    }

    /// All nested children (worktrees, work threads, sidequests, Sidechats) belonging to `parentID`
    /// in `chats`, whether currently active or idle, so subchats are available on every card.
    static func allChildren(of parentID: UUID, in chats: [Companion.ChatSummary]) -> [Companion.ChatSummary] {
        let byID = Dictionary(chats.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return chats.filter { ChatListView.nestingParent($0, in: byID) == parentID }
    }

    /// Families in the order their first entry comes, each the session (its own entry, if it
    /// has one) and its children (active ones first, followed by any idle subchats/worktrees/etc.
    /// so nested threads are always reachable from the card); the rest in runs that share rows.
    static func segments(_ entries: [MobileActivityEntry], chats: [Companion.ChatSummary]) -> [MobileActivityGroup] {
        let byID = Dictionary(chats.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var childrenByParent: [UUID: [Companion.ChatSummary]] = [:]
        for chat in chats {
            if let parentID = ChatListView.nestingParent(chat, in: byID) {
                childrenByParent[parentID, default: []].append(chat)
            }
        }
        var activeChildren: [UUID: [MobileActivityEntry]] = [:]
        var parents: [UUID: Companion.ChatSummary] = [:]
        for entry in entries {
            if let parent = parent(of: entry, in: chats) {
                activeChildren[parent.id, default: []].append(entry)
                parents[parent.id] = parent
            } else if childrenByParent[entry.chat.id] != nil {
                parents[entry.chat.id] = entry.chat
            }
        }
        var heads: [UUID: MobileActivityEntry] = [:]
        for entry in entries where parent(of: entry, in: chats) == nil && parents[entry.chat.id] != nil {
            if heads[entry.chat.id] == nil { heads[entry.chat.id] = entry }
        }
        func mergedChildren(for parentID: UUID) -> [MobileActivityEntry] {
            let active = activeChildren[parentID] ?? []
            let activeIDs = Set(active.map(\.chat.id))
            let idle = (childrenByParent[parentID] ?? [])
                .filter { !activeIDs.contains($0.id) }
                .map { MobileActivityEntry(chat: $0, reply: nil, source: nil) }
            return active + idle
        }
        var result: [MobileActivityGroup] = [], run: [MobileActivityEntry] = [], placed = Set<UUID>()
        func flush() { if !run.isEmpty { result.append(.grid(run)); run = [] } }
        for entry in entries {
            let family = parent(of: entry, in: chats)?.id ?? (parents[entry.chat.id] != nil ? entry.chat.id : nil)
            if let family {
                guard placed.insert(family).inserted, let parent = parents[family] else { continue }
                flush()
                result.append(.family(parent, head: heads[family], children: mergedChildren(for: family)))
            } else { run.append(entry) }
        }
        flush()
        return result
    }

    /// The list's rows: each session's children as icons on its row (the session's own name
    /// when only its children have activity).
    struct Row: Identifiable {
        let entry: MobileActivityEntry
        /// Its sidequests and Sidechats with activity, shown as icons under it.
        var quests: [MobileActivityEntry] = []
        /// A session listed only for its children's activity: its plain row.
        var plain = false
        var id: String { (plain ? "plain:" : "") + entry.id }
    }
    static func flattened(_ entries: [MobileActivityEntry], chats: [Companion.ChatSummary]) -> [Row] {
        segments(entries, chats: chats).flatMap { segment -> [Row] in
            switch segment {
            case .grid(let run): return run.map { Row(entry: $0) }
            case .family(let parent, let head, let children):
                return [head.map { Row(entry: $0, quests: children) }
                        ?? Row(entry: MobileActivityEntry(chat: parent, reply: nil, source: nil), quests: children, plain: true)]
            }
        }
    }
}

private struct MobileActivityEntry: Identifiable, Equatable {
    var chat: Companion.ChatSummary
    let reply: Companion.TurnCompletion?
    let source: String?
    /// A work thread waiting on you, shown as its front thread's row (`source`).
    var needsYouIn: String? = nil
    var title: String {
        let name = source ?? chat.worktreeBranch ?? chat.project ?? chat.title
        return needsYouIn.map { name + " · needs you in " + $0 } ?? name
    }
    var subtitle: String? { needsYouIn != nil ? chat.subtitle : chat.isSidequest ? chat.sidequestTask ?? chat.subtitle : chat.subtitle }
    var id: String {
        reply.map { "reply:\($0.id)" }
            ?? (needsYouIn != nil ? "needs:\(chat.id)" : chat.isRunning ? "working:\(chat.id)" : "queued:\(chat.id)")
    }
    var backend: String { chat.bedrockModel != nil ? "bedrock" : (reply?.backend ?? chat.backend) }
}

/// A non-scrolling native table keeps swipe gestures consistent inside both SwiftUI List
/// and Studio's gallery ScrollView, without stealing vertical scrolling or Back gestures.
private struct MobileActivityRows: UIViewRepresentable {
    let entries: [MobileActivityEntry]
    let busy: Set<UUID>
    let now: Date
    /// The Mac can't be reached: working rows show as last seen, not spinning.
    let stale: Bool
    let open: (Companion.ChatSummary) -> Void
    let rename: (Companion.ChatSummary) -> Void
    let dismiss: (MobileActivityEntry) -> Void
    let archive: (Companion.ChatSummary) -> Void
    let delete: (Companion.ChatSummary) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIView(context: Context) -> ActivityTable {
        let table = ActivityTable(frame: .zero, style: .plain)
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        table.isScrollEnabled = false
        table.backgroundColor = .secondarySystemGroupedBackground
        table.separatorInset = UIEdgeInsets(top: 0, left: 32, bottom: 0, right: 0)
        table.rowHeight = MobileActivityCell.rowHeight(for: table.traitCollection)
        table.estimatedRowHeight = 0
        table.register(MobileActivityCell.self, forCellReuseIdentifier: "activity")
        return table
    }
    func updateUIView(_ table: ActivityTable, context: Context) {
        let previous = context.coordinator.parent
        context.coordinator.parent = self
        if previous.entries.map(\.id) != entries.map(\.id) || table.numberOfRows(inSection: 0) != entries.count {
            table.reloadData()
        } else if previous.entries != entries || previous.busy != busy || previous.now != now || previous.stale != stale {
            for path in table.indexPathsForVisibleRows ?? [] {
                if let cell = table.cellForRow(at: path) { context.coordinator.configure(cell, at: path) }
            }
        }
        table.rowHeight = MobileActivityCell.rowHeight(for: table.traitCollection)
    }
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: ActivityTable, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite else { return nil }
        // Rows are single-line. Measure from their font and padding, without changing the
        // live table's frame/contentSize: doing so feeds UIKit invalidations back into
        // SwiftUI's sizing pass when the connection-error card changes the available room.
        return CGSize(width: width, height: CGFloat(entries.count) * MobileActivityCell.rowHeight(for: uiView.traitCollection))
    }

    final class ActivityTable: UITableView {}

    final class Coordinator: NSObject, UITableViewDataSource, UITableViewDelegate {
        var parent: MobileActivityRows
        init(_ parent: MobileActivityRows) { self.parent = parent }
        func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { parent.entries.count }
        func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
            let cell = tableView.dequeueReusableCell(withIdentifier: "activity", for: indexPath)
            configure(cell, at: indexPath)
            return cell
        }
        func configure(_ cell: UITableViewCell, at indexPath: IndexPath) {
            let entry = parent.entries[indexPath.row]
            let busy = parent.busy.contains(entry.chat.id)
            (cell as? MobileActivityCell)?.configure(entry, busy: busy, now: parent.now, stale: parent.stale)
            cell.accessibilityCustomActions = [
                UIAccessibilityCustomAction(name: "Rename Session") { [weak self] _ in self?.parent.rename(entry.chat); return true },
                UIAccessibilityCustomAction(name: "Dismiss from Activity") { [weak self] _ in self?.parent.dismiss(entry); return true },
                UIAccessibilityCustomAction(name: "Archive Session") { [weak self] _ in self?.parent.archive(entry.chat); return true },
                UIAccessibilityCustomAction(name: "Delete Session") { [weak self] _ in self?.parent.delete(entry.chat); return true }
            ]
        }
        func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
            let chat = parent.entries[indexPath.row].chat
            if !parent.busy.contains(chat.id) { parent.open(chat) }
        }
        func tableView(_ tableView: UITableView, contextMenuConfigurationForRowAt indexPath: IndexPath, point: CGPoint) -> UIContextMenuConfiguration? {
            let entry = parent.entries[indexPath.row]
            guard !parent.busy.contains(entry.chat.id) else { return nil }
            return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
                UIMenu(children: [
                    UIAction(title: "Rename", image: UIImage(systemName: "pencil")) { _ in self?.parent.rename(entry.chat) },
                    UIAction(title: "Dismiss from Activity", image: UIImage(systemName: "checkmark")) { _ in self?.parent.dismiss(entry) },
                    UIAction(title: "Archive", image: UIImage(systemName: "archivebox")) { _ in self?.parent.archive(entry.chat) },
                    UIAction(title: "Delete", image: UIImage(systemName: "trash"), attributes: .destructive) { _ in self?.parent.delete(entry.chat) }
                ])
            }
        }
        /// Swiping left clears the row from Activity: all the way, or partway and tap Dismiss.
        func tableView(_ tableView: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
            let entry = parent.entries[indexPath.row]
            guard !parent.busy.contains(entry.chat.id) else { return nil }
            let dismiss = UIContextualAction(style: .normal, title: "Dismiss") { [weak self] _, _, done in
                done(true)
                tableView.setEditing(false, animated: false)
                // Finish UIKit's swipe transition before SwiftUI changes the row collection.
                DispatchQueue.main.async { self?.parent.dismiss(entry) }
            }
            dismiss.backgroundColor = .systemBlue
            dismiss.image = UIImage(systemName: "checkmark")
            let actions = UISwipeActionsConfiguration(actions: [dismiss])
            actions.performsFirstActionWithFullSwipe = true
            return actions
        }

        /// Swiping right offers Archive and Delete, which change the chat itself, so neither
        /// runs on a full swipe.
        func tableView(_ tableView: UITableView, leadingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
            let entry = parent.entries[indexPath.row]
            guard !parent.busy.contains(entry.chat.id) else { return nil }
            let archive = UIContextualAction(style: .normal, title: "Archive") { [weak self] _, _, done in
                done(true)
                tableView.setEditing(false, animated: false)
                DispatchQueue.main.async { self?.parent.archive(entry.chat) }
            }
            archive.backgroundColor = .systemOrange
            let delete = UIContextualAction(style: .normal, title: "Delete") { [weak self] _, _, done in
                done(true)
                tableView.setEditing(false, animated: false)
                DispatchQueue.main.async { self?.parent.delete(entry.chat) }
            }
            delete.backgroundColor = .systemRed
            let actions = UISwipeActionsConfiguration(actions: [archive, delete])
            actions.performsFirstActionWithFullSwipe = false
            return actions
        }
    }
}

private final class MobileActivityCell: UITableViewCell {
    private let status = UIView()
    private let dot = UIView()
    private let needsIcon = UIImageView(image: UIImage(systemName: "exclamationmark.circle.fill"))
    private let spinner = UIActivityIndicatorView(style: .medium)
    /// In place of the spinner while the Mac can't be reached: last seen working.
    private let lastSeen = UIImageView(image: UIImage(systemName: "clock"))
    private let provider = UIImageView()
    private let name = UILabel()
    private let sidequest = UIImageView(image: UIImage(systemName: "point.topleft.down.to.point.bottomright.curvepath"))
    private let subtitle = UILabel()
    private let time = UILabel()

    static func rowHeight(for traits: UITraitCollection) -> CGFloat {
        let font = UIFontMetrics(forTextStyle: .subheadline).scaledFont(for: .systemFont(ofSize: 15, weight: .medium), compatibleWith: traits)
        // Match the cell's 7pt top/bottom padding, 20pt status and 36pt minimum content.
        return max(36, ceil(max(20, font.lineHeight)) + 14) + 1 / max(1, traits.displayScale)
    }

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        selectionStyle = .none
        backgroundColor = .secondarySystemGroupedBackground
        isAccessibilityElement = true
        accessibilityTraits = .button
        dot.backgroundColor = .systemBlue; dot.layer.cornerRadius = 4
        needsIcon.tintColor = UIColor(Color.attention); needsIcon.isHidden = true
        needsIcon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
        status.addSubview(dot); status.addSubview(needsIcon); status.addSubview(spinner); status.addSubview(lastSeen)
        lastSeen.tintColor = .secondaryLabel; lastSeen.isHidden = true
        lastSeen.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .caption1)
        for view in [dot, needsIcon, spinner, lastSeen] {
            view.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([view.centerXAnchor.constraint(equalTo: status.centerXAnchor), view.centerYAnchor.constraint(equalTo: status.centerYAnchor)])
        }
        NSLayoutConstraint.activate([dot.widthAnchor.constraint(equalToConstant: 8), dot.heightAnchor.constraint(equalToConstant: 8)])
        spinner.transform = CGAffineTransform(scaleX: 0.6, y: 0.6)
        provider.contentMode = .scaleAspectFit
        // Compact, like the Mac's Activity: the status, then the title.
        name.font = UIFontMetrics(forTextStyle: .subheadline).scaledFont(for: .systemFont(ofSize: 15, weight: .medium))
        subtitle.font = .preferredFont(forTextStyle: .caption1); subtitle.textColor = .secondaryLabel
        time.font = .preferredFont(forTextStyle: .caption2); time.textColor = .secondaryLabel
        time.numberOfLines = 2; time.textAlignment = .right
        for label in [name, subtitle, time] { label.adjustsFontForContentSizeCategory = true }
        sidequest.contentMode = .scaleAspectFit; sidequest.tintColor = .secondaryLabel
        let title = UIStackView(arrangedSubviews: [name, sidequest]); title.spacing = 4; title.alignment = .center
        let text = UIStackView(arrangedSubviews: [title, subtitle]); text.axis = .vertical; text.spacing = 2
        subtitle.isHidden = true; time.isHidden = true; provider.isHidden = true
        let row = UIStackView(arrangedSubviews: [status, text]); row.spacing = 10; row.alignment = .center
        row.translatesAutoresizingMaskIntoConstraints = false; contentView.addSubview(row)
        text.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        time.setContentCompressionResistancePriority(.required, for: .horizontal)
        let sidequestWidth = sidequest.widthAnchor.constraint(equalToConstant: 13)
        sidequestWidth.priority = .defaultHigh // A hidden arranged image collapses to zero.
        NSLayoutConstraint.activate([
            status.widthAnchor.constraint(equalToConstant: 14), status.heightAnchor.constraint(equalToConstant: 20),
            provider.widthAnchor.constraint(equalToConstant: 16), provider.heightAnchor.constraint(equalToConstant: 16),
            sidequestWidth, sidequest.heightAnchor.constraint(equalToConstant: 13),
            time.widthAnchor.constraint(lessThanOrEqualToConstant: 80),
            row.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 12),
            row.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -12),
            row.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 7),
            row.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -7),
            contentView.heightAnchor.constraint(greaterThanOrEqualToConstant: 36)
        ])
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(_ entry: MobileActivityEntry, busy: Bool, now: Date, stale: Bool = false) {
        let chat = entry.chat
        let needsYou = entry.needsYouIn != nil || (entry.reply == nil && chat.isWaitingOnYou)
        name.text = entry.title
        sidequest.isHidden = !chat.isSidequest
        subtitle.text = entry.subtitle
        let accent = UIColor(MobileConversationStyle.accent(for: entry.backend))
        provider.image = (entry.backend == "bedrock" ? UIImage(systemName: "cloud.fill") : UIImage(named: (Backend(rawValue: entry.backend) ?? .claude).iconName))?.withRenderingMode(.alwaysTemplate)
        provider.tintColor = accent; spinner.color = accent
        // Waiting on you: yellow (!). New reply: blue dot. Working: spinner.
        needsIcon.isHidden = !needsYou
        dot.isHidden = needsYou || entry.reply == nil
        dot.backgroundColor = .systemBlue
        let working = entry.reply == nil && !needsYou && chat.isRunning
        let hasQueued = (chat.queuedCount ?? 0) > 0
        lastSeen.isHidden = !(working && stale)
        if working && !stale { spinner.startAnimating() } else { spinner.stopAnimating() }
        if busy { time.text = "Updating…" }
        else if let reply = entry.reply {
            time.text = MobileNewReplies.shortRelativeFormatter.localizedString(for: reply.endedAt, relativeTo: now)
        } else if needsYou { time.text = "Needs you" }
        else if working { time.text = stale ? "Last seen working" : "Working" }
        else if hasQueued { time.text = "Queued" }
        else { time.text = "" }
        if needsYou { accessibilityLabel = "Needs you: \(entry.title)" }
        else {
            let kind = working ? (stale ? "Last seen working" : "Working") : (entry.reply != nil ? "New reply" : (hasQueued ? "Queued" : "Ready"))
            accessibilityLabel = "\(kind): \(chat.isSidequest ? entry.title + " · Sidequest" : chat.title)"
        }
        accessibilityValue = [entry.subtitle, time.text].compactMap { $0 }.joined(separator: ", ")
        accessibilityHint = "Opens the chat. Swipe left to clear it from Activity, right to archive or delete."
        accessibilityTraits = busy ? [.button, .notEnabled] : .button
    }
}

/// A sidequest or Sidechat in Activity, as an icon on its session's card or row: tap for its
/// title and state, with Open; hold for the session commands.
private struct MobileQuestIcon: View {
    let entry: MobileActivityEntry
    let stale: Bool
    var fullWidth = false
    let open: () -> Void
    let dismiss: () -> Void
    let archive: () -> Void
    let delete: () -> Void
    @State private var showing = false

    private var chat: Companion.ChatSummary { entry.chat }
    private var title: String {
        if chat.isSidequest, let task = chat.sidequestTask { return task }
        return MobileSidequests.shortTitle(chat)
    }
    private var state: String {
        entry.reply == nil && chat.isWaitingOnYou ? "Needs you"
            : entry.reply != nil ? "New reply"
            : chat.isRunning ? (stale ? "Last seen working" : "Working")
            : (chat.queuedCount ?? 0) > 0 ? "Queued"
            : "Ready"
    }

    var body: some View {
        Button { showing = true } label: {
            HStack(spacing: 6) {
                Image(systemName: chat.nestedKindIcon)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(MobileConversationStyle.accent(for: entry.backend))
                Text(MobileSidequests.shortTitle(chat))
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .frame(maxWidth: fullWidth ? .infinity : nil, alignment: .leading)
                if entry.reply == nil && chat.isWaitingOnYou {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color.attention)
                } else if entry.reply != nil {
                    Circle().fill(.blue).frame(width: 6, height: 6)
                } else if chat.isRunning, !stale {
                    ProgressView().controlSize(.mini).tint(MobileConversationStyle.accent(for: entry.backend))
                        .scaleEffect(0.65)
                        .frame(width: 12, height: 12)
                        .accessibilityIdentifier("quest-working-\(chat.id.uuidString)")
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .frame(maxWidth: fullWidth ? .infinity : nil, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.06)))
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("chat-\(chat.id.uuidString)")
        .accessibilityLabel("\(chat.nestedShortKind) \(title)")
        .accessibilityValue(state)
        .accessibilityAction(named: "Open") { open() }
        .contextMenu {
            Button(action: open) { Label("Open", systemImage: "arrow.up.right") }
            Button(action: dismiss) { Label("Dismiss from Activity", systemImage: "checkmark") }
            Button(action: archive) { Label("Archive", systemImage: "archivebox") }
            Button(role: .destructive, action: delete) { Label("Delete", systemImage: "trash") }
        }
        .popover(isPresented: $showing) {
            VStack(alignment: .leading, spacing: 10) {
                Text(MobileSidequests.shortTitle(chat)).font(.subheadline.weight(.semibold)).lineLimit(2)
                Text(state).font(.caption).foregroundStyle(.secondary)
                // Archive goes at once; Delete asks (Activity's own confirmation).
                QuestBubbleActions(openID: "quest-open", confirmsDelete: false,
                                   open: { showing = false; open() },
                                   archive: { showing = false; archive() },
                                   delete: { showing = false; delete() })
            }
            .padding(14)
            .frame(width: 260)
            .presentationCompactAdaptation(.popover)
        }
    }
}
