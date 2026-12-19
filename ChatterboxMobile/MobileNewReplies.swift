import Observation
import SwiftUI
import UIKit

/// Which chats' replies you've seen on this phone: a chat's finished replies count as new until
/// you open it here. Starts caught up, so the first launch doesn't list old replies.
@MainActor
@Observable
final class MobileSeenReplies {
    static let shared = MobileSeenReplies()
    private let key: String
    private let remoteKey: String
    private let baselineKey: String
    private var seen: [String: Date]
    private var remoteSeen: [String: Date]
    private let baseline: Date

    init(hostID: UUID? = nil) {
        let suffix = hostID.map { "." + $0.uuidString } ?? ""
        key = "mobileSeenReplies" + suffix
        remoteKey = "mobileRemoteSeenReplies" + suffix
        baselineKey = "mobileSeenRepliesSince" + suffix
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
            (chat.workOf == nil || chat.nestedParentID == nil || chat.workSpaceLabel != nil || chat.workOf.flatMap { byID[$0]?.agentID } != nil)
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
    private let key: String
    private struct Record: Codable {
        var through: Date?
        var running: String?
        var savedAt: Date
    }
    private var records: [String: Record]

    init(defaults: UserDefaults = .standard, hostID: UUID? = nil) {
        key = "mobileActivityDismissals" + (hostID.map { "." + $0.uuidString } ?? "")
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
    /// When set (simultaneous multi-Mac Activity), entries are aggregated across every store in order.
    var stores: [MobileStore]? = nil
    let summary: (UUID) -> Companion.ChatSummary?
    let open: (Companion.ChatSummary) -> Void
    var openOnHost: ((Companion.ChatSummary, MobileStore) -> Void)? = nil
    let rename: (Companion.ChatSummary) -> Void
    var renameOnHost: ((Companion.ChatSummary, MobileStore) -> Void)? = nil
    var headingInset: CGFloat = 4
    /// The Activity tab shows every unread reply and cannot be collapsed.
    var dedicated = false
    var query = ""
    var cards = false
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(MobileStore.self) private var store
    @AppStorage("mobileActivityExpanded") private var expanded = true
    @State private var pending: ManagementAction?
    @State private var problem: String?
    @State private var busy = Set<String>()
    @State private var shownPressure: Companion.Pressure?
    @State private var agentsWidth: CGFloat = 0

    private var activeStores: [MobileStore] {
        guard let stores, !stores.isEmpty else { return [store] }
        return stores
    }
    private var isMultiHost: Bool { (store.hosts?.paired.count ?? 0) > 1 }
    private var hostsRefreshKey: String {
        activeStores.map { "\($0.computerKey):\($0.chatListRevision)" }.joined(separator: "|")
    }

    private func busyKey(_ chatID: UUID, on owner: MobileStore) -> String {
        "\(owner.computerKey)-\(chatID.uuidString)"
    }

    private func openChat(_ chat: Companion.ChatSummary, on owner: MobileStore) {
        if let openOnHost { openOnHost(chat, owner) }
        else { open(chat) }
    }

    private func renameChat(_ chat: Companion.ChatSummary, on owner: MobileStore) {
        if let renameOnHost { renameOnHost(chat, owner) }
        else { rename(chat) }
    }

    private func ownerChats(_ owner: MobileStore) -> [Companion.ChatSummary] {
        if stores == nil && owner === store { return chats }
        var seen = Set<UUID>()
        return (owner.chatList?.groups.flatMap(\.chats) ?? []).filter { seen.insert($0.id).inserted }
    }

    private func ownerActivity(_ owner: MobileStore) -> [Companion.TurnCompletion] {
        if stores == nil && owner === store { return activity }
        return owner.chatList?.activity ?? []
    }

    private func ownerSummary(for id: UUID, on owner: MobileStore, byID: [UUID: Companion.ChatSummary]) -> Companion.ChatSummary? {
        if let found = byID[id] { return found }
        if stores == nil && owner === store { return summary(id) }
        return nil
    }

    private struct ManagementAction: Identifiable {
        let owner: MobileStore
        let chat: Companion.ChatSummary
        let deleting: Bool
        var id: String { "\(owner.computerKey)-\(chat.id.uuidString)" }
    }

    private struct HostedActivityChat: Identifiable {
        let owner: MobileStore
        let chat: Companion.ChatSummary
        var id: String { "\(owner.computerKey)-\(chat.id.uuidString)" }
    }

    private struct HostedPressure: Identifiable {
        let owner: MobileStore
        let pressure: Companion.Pressure
        var id: String { owner.computerKey }
    }

    private struct ActivityAgentItem: Identifiable {
        let owner: MobileStore
        let agentID: UUID
        let sessionID: UUID
        let name: String
        let scopeLabel: String
        let agent: Companion.DeskAgent?
        let chat: Companion.ChatSummary?
        var id: String { "\(owner.computerKey)-\(agentID.uuidString)" }
    }

    private func studioNames(for owner: MobileStore) -> [UUID: String] {
        var map: [UUID: String] = [:]
        for group in owner.chatList?.groups ?? [] where group.kind == .studio {
            for chat in group.chats { map[chat.id] = group.title }
        }
        return map
    }

    private func isAgentSession(_ chat: Companion.ChatSummary, on owner: MobileStore) -> Bool {
        if chat.agentID != nil { return true }
        return (owner.latestDesk?.agents ?? []).contains { $0.sessionID == chat.id }
    }

    private func matches(_ chat: Companion.ChatSummary, on owner: MobileStore, studioNames: [UUID: String]) -> Bool {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return true }
        let studio = studioNames[chat.id] ?? ""
        var haystack = [chat.title, chat.project ?? "", studio, chat.workSpaceLabel ?? "", chat.worktreeBranch ?? "", chat.subtitle ?? ""] + (chat.tags ?? [])
        if isMultiHost { haystack.append(owner.computerLabel) }
        return haystack.contains { $0.localizedCaseInsensitiveContains(needle) }
    }

    private func agentItems(
        chatsByHost: [String: [Companion.ChatSummary]],
        byIDByHost: [String: [UUID: Companion.ChatSummary]]
    ) -> [ActivityAgentItem] {
        guard dedicated else { return [] }
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        var items: [ActivityAgentItem] = []

        func isActive(_ item: ActivityAgentItem) -> Bool {
            guard !item.owner.isStale else { return false }
            return item.chat?.isWaitingOnYou == true || item.chat?.isRunning == true || item.agent?.isRunning == true
        }

        func upsert(_ candidate: ActivityAgentItem) {
            if let idx = items.firstIndex(where: { existing in
                existing.agentID == candidate.agentID || existing.sessionID == candidate.sessionID
            }) {
                let existing = items[idx]
                let candidateBetter = (isActive(candidate) && !isActive(existing))
                    || (existing.owner.isStale && !candidate.owner.isStale)
                if candidateBetter { items[idx] = candidate }
                return
            }
            items.append(candidate)
        }

        // Prefer the Desk host (Mac Studio) first so authoritative Desk agents stay in stable order.
        let deskHost = store.hosts?.deskHost
        let orderedStores = activeStores.sorted { a, b in
            let pa = a === deskHost ? 0 : (a.hostID == nil ? 1 : (a === store ? 2 : 3))
            let pb = b === deskHost ? 0 : (b.hostID == nil ? 1 : (b === store ? 2 : 3))
            return pa < pb
        }

        for owner in orderedStores {
            let list = chatsByHost[owner.computerKey] ?? []
            let byID = byIDByHost[owner.computerKey] ?? [:]
            let studios = studioNames(for: owner)
            var seenSessions = Set<UUID>()

            for agent in owner.latestDesk?.agents ?? [] {
                let chat = byID[agent.sessionID]
                if !needle.isEmpty {
                    var haystack = [agent.name, agent.allScopesLabel, agent.lastSummary ?? "", chat?.title ?? ""]
                    if isMultiHost { haystack.append(owner.computerLabel) }
                    guard haystack.contains(where: { $0.localizedCaseInsensitiveContains(needle) }) else { continue }
                }
                seenSessions.insert(agent.sessionID)
                upsert(ActivityAgentItem(
                    owner: owner,
                    agentID: agent.id,
                    sessionID: agent.sessionID,
                    name: agent.name,
                    scopeLabel: agent.displayScopeLabel,
                    agent: agent,
                    chat: chat
                ))
            }

            for chat in list where chat.agentID != nil && !seenSessions.contains(chat.id) {
                if !needle.isEmpty, !matches(chat, on: owner, studioNames: studios) { continue }
                seenSessions.insert(chat.id)
                upsert(ActivityAgentItem(
                    owner: owner,
                    agentID: chat.agentID ?? chat.id,
                    sessionID: chat.id,
                    name: chat.title,
                    scopeLabel: studios[chat.id] ?? chat.project ?? "",
                    agent: nil,
                    chat: chat
                ))
            }
        }
        return items
    }

    private struct ActivitySnapshot {
        let chatsByHost: [String: [Companion.ChatSummary]]
        let childrenByHostParent: [String: [UUID: [Companion.ChatSummary]]]
        let agents: [ActivityAgentItem]
        let workingEntries: [MobileActivityEntry]
        let replyEntries: [MobileActivityEntry]
        let queuedEntries: [MobileActivityEntry]
        let workingSegments: [MobileActivityGroup]
        let replySegments: [MobileActivityGroup]
        let queuedSegments: [MobileActivityGroup]
        let pinned: [HostedActivityChat]
        let recentChats: [HostedActivityChat]
        let pressures: [HostedPressure]
        let allStale: Bool
    }

    private func buildSnapshot() -> ActivitySnapshot {
        let storesList = activeStores
        var chatsByHost: [String: [Companion.ChatSummary]] = [:]
        var byIDByHost: [String: [UUID: Companion.ChatSummary]] = [:]
        var childrenByHostParent: [String: [UUID: [Companion.ChatSummary]]] = [:]
        chatsByHost.reserveCapacity(storesList.count)
        byIDByHost.reserveCapacity(storesList.count)
        childrenByHostParent.reserveCapacity(storesList.count)

        for owner in storesList {
            let host = owner.computerKey
            let list = ownerChats(owner)
            let byID = Dictionary(list.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            var childrenByParent: [UUID: [Companion.ChatSummary]] = [:]
            for chat in list {
                if let parentID = ChatListView.nestingParent(chat, in: byID) {
                    childrenByParent[parentID, default: []].append(chat)
                }
            }
            chatsByHost[host] = list
            byIDByHost[host] = byID
            childrenByHostParent[host] = childrenByParent
        }

        let agents = agentItems(chatsByHost: chatsByHost, byIDByHost: byIDByHost)

        var workingEntries: [MobileActivityEntry] = []
        var replyEntries: [MobileActivityEntry] = []
        var queuedEntries: [MobileActivityEntry] = []
        var pinned: [HostedActivityChat] = []
        var recentChats: [HostedActivityChat] = []

        for owner in storesList {
            let host = owner.computerKey
            let list = chatsByHost[host] ?? []
            let byID = byIDByHost[host] ?? [:]
            let ownerAct = ownerActivity(owner)
            let studios = studioNames(for: owner)
            let ownerAgentSessionIDs = Set((owner.latestDesk?.agents ?? []).map(\.sessionID))
                .union(list.filter { $0.agentID != nil }.map(\.id))
            func isAgent(_ chat: Companion.ChatSummary) -> Bool {
                chat.agentID != nil || ownerAgentSessionIDs.contains(chat.id)
            }

            let ownerReplies = owner.seenReplies.newest(in: ownerAct.filter { completion in
                guard let chat = ownerSummary(for: completion.chatID, on: owner, byID: byID) else { return false }
                if dedicated, isAgent(chat) { return false }
                return matches(chat, on: owner, studioNames: studios) && !owner.dismissals.hides(completion)
            }, limit: dedicated ? .max : 3)

            let ownerWorking = list.filter { chat in
                if dedicated, isAgent(chat) { return false }
                let hasWork = chat.isWaitingOnYou || chat.isRunning || !(chat.activeSubagents?.isEmpty ?? true)
                return hasWork && matches(chat, on: owner, studioNames: studios) && !owner.dismissals.hides(chat, activity: ownerAct)
            }
            .sorted { a, b in
                if a.isWaitingOnYou != b.isWaitingOnYou { return a.isWaitingOnYou }
                return a.updatedAt > b.updatedAt
            }

            let ownerQueued: [Companion.ChatSummary] = dedicated ? list.filter { chat in
                !isAgent(chat)
                    && !chat.isRunning && !chat.isWaitingOnYou
                    && (chat.queuedCount ?? 0) > 0
                    && matches(chat, on: owner, studioNames: studios)
                    && !owner.dismissals.hides(chat, activity: ownerAct)
            }.sorted { $0.updatedAt > $1.updatedAt } : []

            func familyRootID(_ entry: MobileActivityEntry) -> UUID {
                MobileActivityGroup.parent(of: entry, byID: byID)?.id ?? entry.chat.id
            }

            let wEntries = ownerWorking.map { entry($0, reply: nil, on: owner, byID: byID) }
            let wRoots = Set(wEntries.map(familyRootID))
            let wChatIDs = Set(ownerWorking.map(\.id))

            let rEntries = ownerReplies
                .compactMap { reply -> MobileActivityEntry? in
                    guard let chat = ownerSummary(for: reply.chatID, on: owner, byID: byID) else { return nil }
                    let candidate = entry(chat, reply: reply, on: owner, byID: byID)
                    if dedicated, wChatIDs.contains(chat.id) || wRoots.contains(familyRootID(candidate)) { return nil }
                    return candidate
                }
            let activeAndReplyRoots = wRoots.union(rEntries.map(familyRootID))
            let activeAndReplyIDs = wChatIDs.union(rEntries.map(\.chat.id))

            let qEntries = ownerQueued.compactMap { chat -> MobileActivityEntry? in
                guard !activeAndReplyIDs.contains(chat.id) else { return nil }
                let candidate = entry(chat, reply: nil, on: owner, byID: byID)
                guard !activeAndReplyRoots.contains(familyRootID(candidate)) else { return nil }
                return candidate
            }

            let ownerEntries = wEntries + rEntries + qEntries
            let activeFamilyIDs = Set(ownerEntries.map(\.chat.id))
                .union(ownerEntries.compactMap { MobileActivityGroup.parent(of: $0, byID: byID)?.id })

            let ownerPinned: [Companion.ChatSummary] = dedicated ? list.filter {
                $0.pinnedRank != nil
                    && !isAgent($0)
                    && !activeFamilyIDs.contains($0.id)
                    && matches($0, on: owner, studioNames: studios)
            }.sorted { ($0.pinnedRank ?? 0) < ($1.pinnedRank ?? 0) } : []

            let excludedFromRecent = activeFamilyIDs.union(ownerPinned.map(\.id)).union(ownerAgentSessionIDs)
            let ownerRecent = dedicated ? owner.seenReplies.recent(
                in: list.filter { !isAgent($0) && matches($0, on: owner, studioNames: studios) },
                excluding: excludedFromRecent
            ) : []

            workingEntries.append(contentsOf: wEntries)
            replyEntries.append(contentsOf: rEntries)
            queuedEntries.append(contentsOf: qEntries)
            pinned.append(contentsOf: ownerPinned.map { HostedActivityChat(owner: owner, chat: $0) })
            recentChats.append(contentsOf: ownerRecent.map { HostedActivityChat(owner: owner, chat: $0) })
        }

        if storesList.count > 1 {
            workingEntries.sort { a, b in
                if a.chat.isWaitingOnYou != b.chat.isWaitingOnYou { return a.chat.isWaitingOnYou }
                return a.chat.updatedAt > b.chat.updatedAt
            }
            replyEntries.sort { ($0.reply?.endedAt ?? $0.chat.updatedAt) > ($1.reply?.endedAt ?? $1.chat.updatedAt) }
            queuedEntries.sort { $0.chat.updatedAt > $1.chat.updatedAt }
            pinned.sort { a, b in
                let ra = a.chat.pinnedRank ?? Int.max, rb = b.chat.pinnedRank ?? Int.max
                if ra != rb { return ra < rb }
                return a.chat.updatedAt > b.chat.updatedAt
            }
            recentChats.sort { $0.chat.updatedAt > $1.chat.updatedAt }
        }

        let workingSegments = dedicated ? MobileActivityGroup.segments(workingEntries, byIDByHost: byIDByHost, childrenByHostParent: childrenByHostParent) : []
        let replySegments = dedicated ? MobileActivityGroup.segments(replyEntries, byIDByHost: byIDByHost, childrenByHostParent: childrenByHostParent) : []
        let queuedSegments = dedicated ? MobileActivityGroup.segments(queuedEntries, byIDByHost: byIDByHost, childrenByHostParent: childrenByHostParent) : []

        let pressures = storesList.compactMap { owner -> HostedPressure? in
            guard let p = owner.chatList?.pressure, !p.isOK else { return nil }
            return HostedPressure(owner: owner, pressure: p)
        }
        return ActivitySnapshot(
            chatsByHost: chatsByHost,
            childrenByHostParent: childrenByHostParent,
            agents: agents,
            workingEntries: workingEntries,
            replyEntries: replyEntries,
            queuedEntries: queuedEntries,
            workingSegments: workingSegments,
            replySegments: replySegments,
            queuedSegments: queuedSegments,
            pinned: pinned,
            recentChats: recentChats,
            pressures: pressures,
            allStale: storesList.allSatisfy(\.isStale)
        )
    }

    var body: some View {
        let snapshot = buildSnapshot()
        let workingEntries = snapshot.workingEntries
        let replyEntries = snapshot.replyEntries
        let queuedEntries = snapshot.queuedEntries
        let pressures = snapshot.pressures
        let allStale = snapshot.allStale
        let entries = workingEntries + replyEntries + queuedEntries
        Group {
            if dedicated {
                dedicatedContent(snapshot: snapshot)
            } else if !entries.isEmpty || !pressures.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 10) {
                        Button { withAnimation(.easeOut(duration: 0.2)) { expanded.toggle() } } label: {
                            HStack(spacing: 6) {
                                Text("ACTIVITY")
                                Image(systemName: "chevron.right").font(.caption2.weight(.bold))
                                    .rotationEffect(.degrees(expanded ? 90 : 0))
                                Spacer()
                                // Cached while the Mac can't be reached: as last seen, not live.
                                if !workingEntries.isEmpty { Text(allStale ? "\(workingEntries.count) last seen working" : "\(workingEntries.count) working") }
                                if !replyEntries.isEmpty { Text("\(replyEntries.count) new").foregroundStyle(.blue) }
                            }
                            .font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
                            .textCase(nil).padding(.horizontal, headingInset).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Activity, \(replyEntries.count) new replies, \(workingEntries.count) \(allStale ? "last seen working" : "working")")
                        .accessibilityValue(expanded ? "Expanded" : "Collapsed")
                        if let first = pressures.first {
                            Button { shownPressure = first.pressure } label: { MobilePressurePill(pressure: first.pressure, stale: first.owner.isStale) }
                                .buttonStyle(.plain)
                                .padding(.trailing, headingInset)
                                .accessibilityLabel("\(first.pressure.label)\(first.owner.isStale ? ", last seen" : ""). Show readings")
                                .accessibilityIdentifier("mac-pressure")
                        }
                    }
                    if (dedicated || expanded) && !entries.isEmpty {
                        TimelineView(.periodic(from: .now, by: 60)) { context in
                            MobileActivityRows(entries: entries, busy: busy, now: context.date, stale: allStale,
                                               open: { openChat($0.chat, on: $0.owner) },
                                               rename: { renameChat($0.chat, on: $0.owner) },
                                               dismiss: dismiss,
                                               archive: { manage($0.chat, on: $0.owner, deleting: false) },
                                               delete: { manage($0.chat, on: $0.owner, deleting: true) })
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
        .onChange(of: hostsRefreshKey, initial: true) { _, _ in
            for owner in activeStores { owner.dismissals.reconcile(ownerChats(owner)) }
        }
        .task(id: activeStores.map(\.computerKey).joined(separator: ",")) {
            let pending = activeStores.filter { $0.latestDesk == nil }
            guard !pending.isEmpty else { return }
            await withTaskGroup(of: Void.self) { group in
                for owner in pending {
                    group.addTask { @MainActor in
                        _ = try? await owner.desk()
                    }
                }
            }
        }
        .sheet(isPresented: Binding(get: { shownPressure != nil }, set: { if !$0 { shownPressure = nil } })) {
            if let pressure = shownPressure { MobilePressureSheet(pressure: pressure) }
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
        let owner = item.owner
        let avatar = max(36, size - 8)
        let chat = item.chat
        let backend = chat?.displayBackend ?? item.agent?.backend ?? "claude"
        let modelColor = MobileConversationStyle.accent(for: backend)
        let running = !owner.isStale && (chat?.isRunning == true || item.agent?.isRunning == true)
        let waiting = chat?.isWaitingOnYou == true
        let unread = ownerActivity(owner).contains { $0.chatID == item.sessionID && owner.seenReplies.isNew($0) }
        let hasQueued = (chat?.queuedCount ?? 0) > 0
        return Button {
            if let chat {
                openChat(chat, on: owner)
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
                openChat(placeholder, on: owner)
            }
        } label: {
            ZStack(alignment: .bottomTrailing) {
                Group {
                    if let agent = item.agent {
                        MobileAgentAvatar(agent: agent, size: avatar)
                            .environment(owner)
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
        .accessibilityLabel(isMultiHost ? "\(item.name), \(owner.computerLabel)" : item.name)
        .accessibilityIdentifier("activity-agent-\(item.agentID.uuidString)")
        .contextMenu {
            if unread {
                Button { markRead(item.sessionID, on: owner) } label: { Label("Mark as Read", systemImage: "checkmark.circle") }
            }
            if let agent = item.agent {
                Button {
                    Task { _ = try? await owner.runDeskAgent(agent.id) }
                } label: {
                    Label("Check Now", systemImage: "arrow.clockwise")
                }
                .disabled(running)
            }
            if let chat {
                Button { togglePin(chat, on: owner) } label: {
                    Label(chat.pinnedRank == nil ? "Pin to Top" : "Unpin", systemImage: chat.pinnedRank == nil ? "pin" : "pin.slash")
                }
                Button { renameChat(chat, on: owner) } label: { Label("Rename", systemImage: "pencil") }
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

    private var cardExpansion: MobileCardFamilyExpansion { .shared }

    private enum ActivityGridItem: Identifiable {
        case entry(MobileActivityEntry)
        case family(owner: MobileStore, parent: Companion.ChatSummary, head: MobileActivityEntry?, children: [MobileActivityEntry])

        var id: String {
            switch self {
            case .entry(let entry): return "entry-\(entry.id)"
            case .family(let owner, let parent, _, _): return "family-\(owner.computerKey)-\(parent.id.uuidString)"
            }
        }
    }

    @ViewBuilder
    private func cardGrid(for segments: [MobileActivityGroup]) -> some View {
        let items: [ActivityGridItem] = segments.flatMap { segment -> [ActivityGridItem] in
            switch segment {
            case .grid(let run):
                return run.map { .entry($0) }
            case .family(let owner, let parent, let head, let children):
                return [.family(owner: owner, parent: parent, head: head, children: children)]
            }
        }
        MobileAdaptiveCardGrid(
            items: items,
            columns: cardColumns,
            spacing: 10,
            isFullWidth: { item in
                if case .family(let owner, let parent, _, _) = item {
                    return cardExpansion.isExpanded(parent.id, host: owner.computerKey)
                }
                return false
            }
        ) { item in
            switch item {
            case .entry(let entry):
                expandedEntry(entry, card: true)
            case .family(let owner, let parent, let head, let children):
                familyCard(owner: owner, parent, head: head, children: children)
            }
        }
    }

    @ViewBuilder
    private func listRows(for segments: [MobileActivityGroup]) -> some View {
        ForEach(MobileActivityGroup.rows(from: segments)) { row in
            let entry = row.entry
            VStack(alignment: .leading, spacing: 6) {
                if row.plain {
                    ChatRow(chat: entry.chat) { openChat(entry.chat, on: entry.owner) }
                        .environment(entry.owner)
                } else {
                    expandedEntry(entry, card: false)
                }
                if !row.quests.isEmpty { questIcons(row.quests).padding(.leading, 26) }
            }
            .padding(.vertical, 8)
            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                Button { dismiss(entry) } label: { Label("Dismiss", systemImage: "checkmark") }.tint(.blue)
            }
            .swipeActions(edge: .leading, allowsFullSwipe: false) {
                Button { manage(entry.chat, on: entry.owner, deleting: false) } label: { Label("Archive", systemImage: "archivebox") }.tint(.orange)
                Button(role: .destructive) { manage(entry.chat, on: entry.owner, deleting: true) } label: { Label("Delete", systemImage: "trash") }
            }
        }
    }

    /// The dedicated Activity page mirrors Mac's Activity sidebar: Agents circle grid at top,
    /// then separated Working, New replies (+ Mark read), Queued, Pinned, and cross-device Recent.
    @ViewBuilder
    private func dedicatedContent(snapshot: ActivitySnapshot) -> some View {
        let agents = snapshot.agents
        let workingSegments = snapshot.workingSegments
        let replySegments = snapshot.replySegments
        let queuedSegments = snapshot.queuedSegments
        let replyEntries = snapshot.replyEntries
        let pinned = snapshot.pinned
        let recent = snapshot.recentChats
        let pressures = snapshot.pressures
        let childrenByHostParent = snapshot.childrenByHostParent
        let allStale = snapshot.allStale

        let workingCount = MobileActivityGroup.rowCount(of: workingSegments)
        let replyCount = MobileActivityGroup.rowCount(of: replySegments)
        let queuedCount = MobileActivityGroup.rowCount(of: queuedSegments)
        let activeCount = workingCount + replyCount + queuedCount
        let hasAnything = !agents.isEmpty || activeCount > 0 || !pinned.isEmpty || !recent.isEmpty
        if !hasAnything {
            VStack(alignment: .leading, spacing: 16) {
                pressureRow(pressures).padding(.horizontal, 16)
                if let listSearchField { listSearchField.padding(.horizontal, 16) }
                dedicatedHeader(workingCount: workingCount, replyCount: replyCount).padding(.horizontal, 16)
                ContentUnavailableView(query.isEmpty ? "All caught up" : "No matching activity", systemImage: "checkmark.circle",
                    description: Text(query.isEmpty ? "Working sessions, requests for you and new replies appear here." : "Try another session name, Studio, or tag."))
                    .accessibilityIdentifier("activity-empty")
            }
        } else if cards {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    pressureRow(pressures)
                    if let listSearchField { listSearchField }
                    dedicatedHeader(workingCount: workingCount, replyCount: replyCount)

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
                            if !workingSegments.isEmpty {
                                VStack(alignment: .leading, spacing: 8) {
                                    sectionHeader(title: "Working", count: workingCount, spinning: !allStale, icon: allStale ? "clock" : nil)
                                    cardGrid(for: workingSegments)
                                }
                            }
                            if !replySegments.isEmpty {
                                VStack(alignment: .leading, spacing: 8) {
                                    sectionHeader(
                                        title: "New replies",
                                        count: replyCount,
                                        dotColor: .blue,
                                        trailingAction: ("Mark read", "activity-mark-all-read", { markAllRead(replyEntries) })
                                    )
                                    cardGrid(for: replySegments)
                                }
                            }
                            if !queuedSegments.isEmpty {
                                VStack(alignment: .leading, spacing: 8) {
                                    sectionHeader(title: "Queued", count: queuedCount, icon: "clock", iconColor: .blue)
                                    cardGrid(for: queuedSegments)
                                }
                            }
                        }
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("activity-cards")
                    }

                    if !pinned.isEmpty {
                        if activeCount > 0 { Divider().opacity(0.45) }
                        VStack(alignment: .leading, spacing: 8) {
                            sectionHeader(title: "Pinned", count: pinned.count, icon: "pin.fill", iconColor: .orange)
                            MobileAdaptiveCardGrid(
                                items: pinned,
                                columns: cardColumns,
                                spacing: 10,
                                isFullWidth: { item in
                                    let kids = childrenByHostParent[item.owner.computerKey]?[item.chat.id] ?? []
                                    return !kids.isEmpty && cardExpansion.isExpanded(item.chat.id, host: item.owner.computerKey)
                                }
                            ) { item in
                                secondaryThread(item, children: childrenByHostParent[item.owner.computerKey]?[item.chat.id] ?? [], card: true, idPrefix: "activity-pinned-")
                            }
                            .accessibilityIdentifier("activity-pinned-cards")
                        }
                    }

                    if !recent.isEmpty {
                        if activeCount > 0 || !pinned.isEmpty { Divider().opacity(0.45) }
                        VStack(alignment: .leading, spacing: 8) {
                            sectionHeader(title: "Recent", count: recent.count, dotColor: .secondary.opacity(0.45))
                            MobileAdaptiveCardGrid(
                                items: recent,
                                columns: cardColumns,
                                spacing: 10,
                                isFullWidth: { item in
                                    let kids = childrenByHostParent[item.owner.computerKey]?[item.chat.id] ?? []
                                    return !kids.isEmpty && cardExpansion.isExpanded(item.chat.id, host: item.owner.computerKey)
                                }
                            ) { item in
                                secondaryThread(item, children: childrenByHostParent[item.owner.computerKey]?[item.chat.id] ?? [], card: true, idPrefix: "activity-recent-")
                            }
                            .accessibilityIdentifier("activity-recent-cards")
                        }
                    }
                }
                .padding(16)
            }
        } else {
            List {
                if !pressures.isEmpty || listSearchField != nil || (sizeClass == .regular && listSearchField != nil) || !agents.isEmpty || activeCount == 0 {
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
                            pressureRow(pressures)
                            if let listSearchField { listSearchField }
                            dedicatedHeader(workingCount: workingCount, replyCount: replyCount)
                        }
                        .textCase(nil)
                    }
                }

                if !workingSegments.isEmpty {
                    Section {
                        listRows(for: workingSegments)
                    } header: {
                        sectionHeader(title: "Working", count: workingCount, spinning: !allStale, icon: allStale ? "clock" : nil)
                            .textCase(nil)
                    }
                }

                if !replySegments.isEmpty {
                    Section {
                        listRows(for: replySegments)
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

                if !queuedSegments.isEmpty {
                    Section {
                        listRows(for: queuedSegments)
                    } header: {
                        sectionHeader(title: "Queued", count: queuedCount, icon: "clock", iconColor: .blue)
                            .textCase(nil)
                    }
                }

                if !pinned.isEmpty {
                    Section {
                        ForEach(pinned) { item in
                            secondaryThread(item, children: childrenByHostParent[item.owner.computerKey]?[item.chat.id] ?? [], card: false, idPrefix: "activity-pinned-").padding(.vertical, 8)
                                .swipeActions(edge: .leading, allowsFullSwipe: false) {
                                    Button { manage(item.chat, on: item.owner, deleting: false) } label: { Label("Archive", systemImage: "archivebox") }.tint(.orange)
                                    Button(role: .destructive) { manage(item.chat, on: item.owner, deleting: true) } label: { Label("Delete", systemImage: "trash") }
                                }
                        }
                    } header: {
                        sectionHeader(title: "Pinned", count: pinned.count, icon: "pin.fill", iconColor: .orange)
                            .textCase(nil)
                    }
                }

                if !recent.isEmpty {
                    Section {
                        ForEach(recent) { item in
                            secondaryThread(item, children: childrenByHostParent[item.owner.computerKey]?[item.chat.id] ?? [], card: false, idPrefix: "activity-recent-").padding(.vertical, 8)
                                .swipeActions(edge: .leading, allowsFullSwipe: false) {
                                    Button { manage(item.chat, on: item.owner, deleting: false) } label: { Label("Archive", systemImage: "archivebox") }.tint(.orange)
                                    Button(role: .destructive) { manage(item.chat, on: item.owner, deleting: true) } label: { Label("Delete", systemImage: "trash") }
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

    private func hubOrigin(for chat: Companion.ChatSummary) -> String? {
        guard let hub = chat.hubName?.trimmingCharacters(in: .whitespacesAndNewlines), !hub.isEmpty else {
            return nil
        }
        if let space = chat.spaceName?.trimmingCharacters(in: .whitespacesAndNewlines), !space.isEmpty {
            return "\(hub) \u{203A} \(space)"
        }
        return hub
    }

    private func deskStatus(for chat: Companion.ChatSummary, on owner: MobileStore) -> Companion.DeskCardStatus? {
        if let raw = chat.deskStatus, let parsed = Companion.DeskCardStatus(rawValue: raw) {
            return parsed
        }
        let desk = owner.hosts?.deskHost.latestDesk ?? owner.latestDesk
        return Companion.DeskCardStatus.status(
            for: chat.id,
            in: desk,
            isRunning: !owner.isStale && chat.isRunning
        )
    }

    private func familyCard(owner: MobileStore, _ parent: Companion.ChatSummary, head: MobileActivityEntry?, children: [MobileActivityEntry]) -> some View {
        let childWaiting = children.contains(where: { $0.reply == nil && $0.chat.isWaitingOnYou })
        let childWorking = !owner.isStale && children.contains(where: { $0.chat.isRunning })
        let childUnread = children.contains(where: { $0.reply != nil })
        let workingTint = children.first(where: { $0.chat.isRunning }).map { MobileConversationStyle.accent(for: $0.chat.displayBackend) } ?? .secondary
        let expanded = cardExpansion.isExpanded(parent.id, host: owner.computerKey)
        let shownHead: MobileActivityEntry? = head.map { entry in
            var copy = entry
            if childWaiting { copy.chat.isWaitingOnYou = true }
            return copy
        }
        let subagents = (shownHead?.chat.activeSubagents ?? parent.activeSubagents) ?? []
        let subagentBackend = shownHead?.chat.displayBackend ?? parent.displayBackend
        return MobileFamilyCard(
            parentID: parent.id,
            childCount: children.count,
            expanded: expanded,
            cornerRadius: 14,
            hasWaitingChild: childWaiting,
            hasWorkingChild: childWorking,
            hasUnreadChild: childUnread,
            workingTint: workingTint,
            accessibilityID: "activity-family-\(parent.id.uuidString)",
            onToggle: { cardExpansion.toggle(parent.id, host: owner.computerKey) }
        ) {
            VStack(alignment: .leading, spacing: 0) {
                if let shownHead {
                    expandedEntry(shownHead, card: true, embedded: true)
                } else {
                    ChatCard(
                        chat: Self.familyShown(parent, children, stale: owner.isStale),
                        originText: hubOrigin(for: parent),
                        deskStatus: deskStatus(for: parent, on: owner),
                        embedded: true
                    ) { openChat(parent, on: owner) }
                }
                if !subagents.isEmpty {
                    MobileSubagentPills(tasks: subagents, backend: subagentBackend, stale: owner.isStale)
                        .padding(.horizontal, 9)
                        .padding(.bottom, 5)
                }
            }
        } nested: {
            questIcons(children, fullWidth: true)
        }
        .environment(owner)
    }

    /// A session's sidequests and Sidechats with activity, as compact rows (full-width inside cards)
    /// with a smaller icon and the sidequest's title. Tapping one shows details, with Open.
    private func questIcons(_ entries: [MobileActivityEntry], fullWidth: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(entries) { entry in
                MobileQuestIcon(entry: entry, stale: entry.owner.isStale, fullWidth: fullWidth,
                                open: { openChat(entry.chat, on: entry.owner) },
                                dismiss: { dismiss(entry) },
                                archive: { manage(entry.chat, on: entry.owner, deleting: false) },
                                delete: { manage(entry.chat, on: entry.owner, deleting: true) })
                    .environment(entry.owner)
                    .disabled(busy.contains(busyKey(entry.chat.id, on: entry.owner)))
            }
        }
    }

    private func secondaryThread(_ item: HostedActivityChat, children: [Companion.ChatSummary], card: Bool, idPrefix: String) -> some View {
        let owner = item.owner
        let chat = item.chat
        var display = chat
        if owner.isStale { display.isRunning = false }
        let origin = hubOrigin(for: chat)
        let desk = deskStatus(for: chat, on: owner)
        return Group {
            if card {
                if children.isEmpty {
                    ChatCard(chat: display, originText: origin, deskStatus: desk) { openChat(chat, on: owner) }
                } else {
                    let expanded = cardExpansion.isExpanded(chat.id, host: owner.computerKey)
                    let childWaiting = children.contains(where: \.isWaitingOnYou)
                    let childWorking = !owner.isStale && children.contains(where: \.isRunning)
                    let ownerActivity = owner.chatList?.activity ?? []
                    let childUnread = children.contains { child in
                        ownerActivity.contains { $0.chatID == child.id && owner.seenReplies.isNew($0) }
                    }
                    let workingTint = children.first(where: \.isRunning).map { MobileConversationStyle.accent(for: $0.displayBackend) } ?? .secondary
                    MobileFamilyCard(
                        parentID: chat.id,
                        childCount: children.count,
                        expanded: expanded,
                        cornerRadius: 14,
                        hasWaitingChild: childWaiting,
                        hasWorkingChild: childWorking,
                        hasUnreadChild: childUnread,
                        workingTint: workingTint,
                        accessibilityID: idPrefix + chat.id.uuidString,
                        onToggle: { cardExpansion.toggle(chat.id, host: owner.computerKey) }
                    ) {
                        VStack(alignment: .leading, spacing: 0) {
                            ChatCard(chat: display, originText: origin, deskStatus: desk, embedded: true) { openChat(chat, on: owner) }
                            if let subagents = display.activeSubagents, !subagents.isEmpty {
                                MobileSubagentPills(tasks: subagents, backend: display.displayBackend, stale: owner.isStale)
                                    .padding(.horizontal, 9)
                                    .padding(.bottom, 5)
                            }
                        }
                    } nested: {
                        MobileSidequestIcons(quests: children, fullWidth: true, open: { openChat($0, on: owner) })
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    ChatRow(chat: display) { openChat(chat, on: owner) }
                    if !children.isEmpty { MobileSidequestIcons(quests: children, open: { openChat($0, on: owner) }).padding(.leading, 26) }
                }
            }
        }
        .environment(owner)
        .accessibilityIdentifier(idPrefix + chat.id.uuidString)
        .contextMenu {
            if desk != nil || owner.hasDeskCard(for: chat) {
                Button { owner.revealOnDesk(chatID: chat.id) } label: {
                    Label("Go to Desk", systemImage: "lamp.desk")
                }
            }
            Button { togglePin(chat, on: owner) } label: {
                Label(chat.pinnedRank == nil ? "Pin to Top" : "Unpin", systemImage: chat.pinnedRank == nil ? "pin" : "pin.slash")
            }
            Button { renameChat(chat, on: owner) } label: { Label("Rename", systemImage: "pencil") }
            Button { manage(chat, on: owner, deleting: false) } label: { Label("Archive", systemImage: "archivebox") }
            Button(role: .destructive) { manage(chat, on: owner, deleting: true) } label: { Label("Delete", systemImage: "trash") }
        }
        .disabled(busy.contains(busyKey(chat.id, on: owner)))
    }

    /// The Mac's pressure, when it's under some: a warning pill on its own row, above search.
    @ViewBuilder private func pressureRow(_ pressures: [HostedPressure]) -> some View {
        if !pressures.isEmpty {
            HStack(spacing: 8) {
                ForEach(pressures) { item in
                    Button { shownPressure = item.pressure } label: {
                        HStack(spacing: 4) {
                            if isMultiHost { ComputerIcon(item.owner.defaultComputerLabel, displayName: item.owner.computerLabel) }
                            MobilePressurePill(pressure: item.pressure, stale: item.owner.isStale)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(isMultiHost ? item.owner.computerLabel + ": " : "")\(item.pressure.label)\(item.owner.isStale ? ", last seen" : ""). Show readings")
                    .accessibilityIdentifier("mac-pressure")
                }
            }
        }
    }

    private func dedicatedHeader(workingCount: Int, replyCount: Int) -> some View {
        HStack(spacing: 10) {
            Text("\(workingCount) active · \(replyCount) new").font(.subheadline).foregroundStyle(.secondary)
            Spacer(minLength: 0)
            // The open Duo: list or cards here, not in the ⋯ menu (Shelby, 2026-11-20).
            if sizeClass == .regular, listSearchField != nil { ListLayoutToggle(cards: $cardsSetting) }
        }
    }

    private func expandedEntry(_ entry: MobileActivityEntry, card: Bool, embedded: Bool = false) -> some View {
        let owner = entry.owner
        var display = entry.chat
        if let source = entry.source { display.project = source }
        if let needs = entry.needsYouIn {
            display.isWaitingOnYou = true
            display.subtitle = "Needs you in " + needs + (entry.subtitle.map { " · " + $0 } ?? "")
        }
        if owner.isStale { display.isRunning = false }
        let needsYou = entry.needsYouIn != nil || (entry.reply == nil && entry.chat.isWaitingOnYou)
        let isWorking = entry.reply == nil && !needsYou && entry.chat.isRunning
        let hasQueued = (entry.chat.queuedCount ?? 0) > 0
        let state = needsYou ? "Needs you"
            : entry.reply != nil ? "New reply"
            : isWorking ? (owner.isStale ? "Last seen working" : "Working")
            : hasQueued ? "Queued"
            : "Ready"
        let space = entry.chat.workSpaceLabel
        let origin = hubOrigin(for: entry.chat)
        let desk = deskStatus(for: entry.chat, on: owner)
        let labelPlace = origin ?? space
        let baseLabel = state + ": " + (entry.reply != nil ? entry.chat.title : entry.title)
            + (labelPlace.map { " · " + $0 } ?? "")
        let label = isMultiHost ? baseLabel + ", " + owner.computerLabel : baseLabel
        return TimelineView(.periodic(from: .now, by: 60)) { context in
            let relative = entry.reply.map { Self.shortRelativeFormatter.localizedString(for: $0.endedAt, relativeTo: context.date) }
            let rowStatus = [space, relative ?? state].compactMap { $0 }.joined(separator: " · ")
            let accessibilityStatus = relative.map { state + " · " + $0 } ?? state
            let deskVoiceOver = desk.map { "Desk: \($0.accessibilityLabel)" }
            let cardStatus: String? = if let needs = entry.needsYouIn {
                "Needs you in \(needs)"
            } else if needsYou && desk != .needsYou {
                "Needs you"
            } else if isWorking, owner.isStale {
                "Last seen working"
            } else {
                nil
            }
            Group {
                if card {
                    ChatCard(
                        chat: display,
                        isNew: entry.reply != nil,
                        status: (origin == nil ? space : nil) ?? cardStatus,
                        originText: origin,
                        deskStatus: desk,
                        embedded: embedded
                    ) { openChat(entry.chat, on: owner) }
                } else {
                    ChatRow(chat: display, status: rowStatus, isNew: entry.reply != nil) { openChat(entry.chat, on: owner) }
                }
            }
            .environment(owner)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(label)
            .accessibilityValue([entry.subtitle, deskVoiceOver, accessibilityStatus].compactMap { $0 }.joined(separator: ", "))
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { openChat(entry.chat, on: owner) }
            .accessibilityAction(named: "Dismiss from Activity") { dismiss(entry) }
            .accessibilityAction(named: "Rename Session") { renameChat(entry.chat, on: owner) }
            .contextMenu {
                if desk != nil || owner.hasDeskCard(for: entry.chat) {
                    Button { owner.revealOnDesk(chatID: entry.chat.id) } label: {
                        Label("Go to Desk", systemImage: "lamp.desk")
                    }
                }
                if entry.reply != nil {
                    Button { markRead(entry.chat.id, on: owner) } label: { Label("Mark as Read", systemImage: "checkmark.circle") }
                }
                Button { dismiss(entry) } label: { Label("Dismiss from Activity", systemImage: "eye.slash") }
                Divider()
                Button { togglePin(entry.chat, on: owner) } label: {
                    Label(entry.chat.pinnedRank == nil ? "Pin to Top" : "Unpin", systemImage: entry.chat.pinnedRank == nil ? "pin" : "pin.slash")
                }
                Button { renameChat(entry.chat, on: owner) } label: { Label("Rename", systemImage: "pencil") }
                if !entry.chat.isMainChatterboxThread {
                    Button { manage(entry.chat, on: owner, deleting: false) } label: { Label("Archive", systemImage: "archivebox") }
                    Button(role: .destructive) { manage(entry.chat, on: owner, deleting: true) } label: { Label("Delete", systemImage: "trash") }
                }
            }
            .disabled(busy.contains(busyKey(entry.chat.id, on: owner)))
        }
    }

    private func markRead(_ chatID: UUID, on owner: MobileStore) {
        owner.seenReplies.markSeen(chatID)
        owner.markSeen(chatID)
    }

    private func markAllRead(_ replyEntries: [MobileActivityEntry]) {
        for entry in replyEntries {
            markRead(entry.chat.id, on: entry.owner)
        }
    }

    private func togglePin(_ chat: Companion.ChatSummary, on owner: MobileStore) {
        let key = busyKey(chat.id, on: owner)
        guard busy.insert(key).inserted else { return }
        let next = chat.pinnedRank == nil
        Task { @MainActor in
            defer { busy.remove(key) }
            do {
                _ = try await owner.setPinned(chat.id, next)
                await owner.loadChats()
            } catch { problem = error.localizedDescription }
        }
    }

    private func entry(_ chat: Companion.ChatSummary, reply: Companion.TurnCompletion?, on owner: MobileStore, byID: [UUID: Companion.ChatSummary]) -> MobileActivityEntry {
        let parent = chat.sidequestOf.flatMap { byID[$0] }
        return MobileActivityEntry(owner: owner, chat: chat, reply: reply, source: parent.map { $0.project ?? $0.title })
    }

    private func dismiss(_ entry: MobileActivityEntry) {
        entry.owner.dismissals.dismiss(entry.chat, reply: entry.reply, activity: ownerActivity(entry.owner))
    }

    private func manage(_ chat: Companion.ChatSummary, on owner: MobileStore, deleting: Bool) {
        let action = ManagementAction(owner: owner, chat: chat, deleting: deleting)
        if deleting || chat.isRunning { pending = action }
        else { perform(action) }
    }

    private func perform(_ action: ManagementAction) {
        let key = busyKey(action.chat.id, on: action.owner)
        guard busy.insert(key).inserted else { return }
        Task { @MainActor in
            defer { busy.remove(key) }
            do {
                if action.deleting { try await action.owner.deleteChat(action.chat.id) }
                else { _ = try await action.owner.setArchived(true, chat: action.chat.id) }
                await action.owner.loadChats()
            } catch { problem = error.localizedDescription }
        }
    }
}

/// Activity's entries with each sidequest's and Sidechat's under the session that started it
/// (when that session is still listed), as the lists nest them.
private enum MobileActivityGroup: Identifiable {
    case grid([MobileActivityEntry])
    case family(owner: MobileStore, parent: Companion.ChatSummary, head: MobileActivityEntry?, children: [MobileActivityEntry])

    var id: String {
        switch self {
        case .grid(let run): "grid:" + (run.first?.id ?? "")
        case .family(let owner, let parent, _, _): "family:\(owner.computerKey):\(parent.id.uuidString)"
        }
    }

    /// The top-level session an entry sits under: worktrees, work threads, sidequests, and
    /// Sidechats (walking up so a worktree's child also folds into the project card).
    static func parent(of entry: MobileActivityEntry, byID: [UUID: Companion.ChatSummary]) -> Companion.ChatSummary? {
        guard entry.needsYouIn == nil else { return nil }
        return ChatListView.nestingParent(entry.chat, in: byID).flatMap { byID[$0] }
    }

    /// Families in the order their first entry comes, each the session (its own entry, if it
    /// has one) and its children (active ones first, followed by any idle subchats/worktrees/etc.
    /// so nested threads are always reachable from the card); the rest in runs that share rows.
    /// Grouping stays strictly within each Mac so identical UUIDs on different Macs never mix.
    @MainActor static func segments(
        _ entries: [MobileActivityEntry],
        byIDByHost: [String: [UUID: Companion.ChatSummary]],
        childrenByHostParent: [String: [UUID: [Companion.ChatSummary]]]
    ) -> [MobileActivityGroup] {
        guard !entries.isEmpty else { return [] }
        struct HostChatKey: Hashable {
            let host: String
            let id: UUID
        }
        var activeChildren: [HostChatKey: [MobileActivityEntry]] = [:]
        var parents: [HostChatKey: (MobileStore, Companion.ChatSummary)] = [:]
        for entry in entries {
            let host = entry.owner.computerKey
            let byID = byIDByHost[host] ?? [:]
            if let parent = parent(of: entry, byID: byID) {
                let key = HostChatKey(host: host, id: parent.id)
                activeChildren[key, default: []].append(entry)
                parents[key] = (entry.owner, parent)
            } else if childrenByHostParent[host]?[entry.chat.id] != nil {
                let key = HostChatKey(host: host, id: entry.chat.id)
                parents[key] = (entry.owner, entry.chat)
            }
        }
        var heads: [HostChatKey: MobileActivityEntry] = [:]
        for entry in entries {
            let host = entry.owner.computerKey
            let byID = byIDByHost[host] ?? [:]
            let key = HostChatKey(host: host, id: entry.chat.id)
            if parent(of: entry, byID: byID) == nil && parents[key] != nil && heads[key] == nil {
                heads[key] = entry
            }
        }
        func mergedChildren(for key: HostChatKey, owner: MobileStore) -> [MobileActivityEntry] {
            let active = activeChildren[key] ?? []
            let activeIDs = Set(active.map(\.chat.id))
            let idle = (childrenByHostParent[key.host]?[key.id] ?? [])
                .filter { !activeIDs.contains($0.id) }
                .map { MobileActivityEntry(owner: owner, chat: $0, reply: nil, source: nil) }
            return active + idle
        }
        var result: [MobileActivityGroup] = [], run: [MobileActivityEntry] = [], placed = Set<HostChatKey>()
        func flush() { if !run.isEmpty { result.append(.grid(run)); run = [] } }
        for entry in entries {
            let host = entry.owner.computerKey
            let byID = byIDByHost[host] ?? [:]
            let selfKey = HostChatKey(host: host, id: entry.chat.id)
            let familyKey: HostChatKey? = parent(of: entry, byID: byID).map { HostChatKey(host: host, id: $0.id) }
                ?? (parents[selfKey] != nil ? selfKey : nil)
            if let familyKey {
                guard placed.insert(familyKey).inserted, let (owner, parent) = parents[familyKey] else { continue }
                flush()
                result.append(.family(owner: owner, parent: parent, head: heads[familyKey], children: mergedChildren(for: familyKey, owner: owner)))
            } else { run.append(entry) }
        }
        flush()
        return result
    }

    static func rowCount(of segments: [MobileActivityGroup]) -> Int {
        segments.reduce(0) { total, segment in
            switch segment {
            case .grid(let run): total + run.count
            case .family: total + 1
            }
        }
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
    static func rows(from segments: [MobileActivityGroup]) -> [Row] {
        segments.flatMap { segment -> [Row] in
            switch segment {
            case .grid(let run): return run.map { Row(entry: $0) }
            case .family(let owner, let parent, let head, let children):
                return [head.map { Row(entry: $0, quests: children) }
                        ?? Row(entry: MobileActivityEntry(owner: owner, chat: parent, reply: nil, source: nil), quests: children, plain: true)]
            }
        }
    }
}

private struct MobileActivityEntry: Identifiable, Equatable {
    let owner: MobileStore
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
        let base = reply.map { "reply:\($0.id)" }
            ?? (needsYouIn != nil ? "needs:\(chat.id)" : chat.isRunning ? "working:\(chat.id)" : "queued:\(chat.id)")
        return "\(owner.computerKey):\(base)"
    }
    var backend: String { chat.bedrockModel != nil ? "bedrock" : (reply?.backend ?? chat.backend) }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.owner === rhs.owner
            && lhs.chat == rhs.chat
            && lhs.reply == rhs.reply
            && lhs.source == rhs.source
            && lhs.needsYouIn == rhs.needsYouIn
    }
}

/// A non-scrolling native table keeps swipe gestures consistent inside both SwiftUI List
/// and Studio's gallery ScrollView, without stealing vertical scrolling or Back gestures.
private struct MobileActivityRows: UIViewRepresentable {
    let entries: [MobileActivityEntry]
    let busy: Set<String>
    let now: Date
    /// The Mac can't be reached: working rows show as last seen, not spinning.
    let stale: Bool
    let open: (MobileActivityEntry) -> Void
    let rename: (MobileActivityEntry) -> Void
    let dismiss: (MobileActivityEntry) -> Void
    let archive: (MobileActivityEntry) -> Void
    let delete: (MobileActivityEntry) -> Void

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
        private func busyKey(_ entry: MobileActivityEntry) -> String { "\(entry.owner.computerKey)-\(entry.chat.id.uuidString)" }
        func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { parent.entries.count }
        func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
            let cell = tableView.dequeueReusableCell(withIdentifier: "activity", for: indexPath)
            configure(cell, at: indexPath)
            return cell
        }
        func configure(_ cell: UITableViewCell, at indexPath: IndexPath) {
            let entry = parent.entries[indexPath.row]
            let busy = parent.busy.contains(busyKey(entry))
            (cell as? MobileActivityCell)?.configure(entry, busy: busy, now: parent.now, stale: entry.owner.isStale)
            var actions = [
                UIAccessibilityCustomAction(name: "Rename Session") { [weak self] _ in self?.parent.rename(entry); return true },
                UIAccessibilityCustomAction(name: "Dismiss from Activity") { [weak self] _ in self?.parent.dismiss(entry); return true }
            ]
            if !entry.chat.isMainChatterboxThread {
                actions += [
                    UIAccessibilityCustomAction(name: "Archive Session") { [weak self] _ in self?.parent.archive(entry); return true },
                    UIAccessibilityCustomAction(name: "Delete Session") { [weak self] _ in self?.parent.delete(entry); return true }
                ]
            }
            cell.accessibilityCustomActions = actions
        }
        func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
            let entry = parent.entries[indexPath.row]
            if !parent.busy.contains(busyKey(entry)) { parent.open(entry) }
        }
        func tableView(_ tableView: UITableView, contextMenuConfigurationForRowAt indexPath: IndexPath, point: CGPoint) -> UIContextMenuConfiguration? {
            let entry = parent.entries[indexPath.row]
            guard !parent.busy.contains(busyKey(entry)) else { return nil }
            return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
                var items: [UIMenuElement] = [
                    UIAction(title: "Rename", image: UIImage(systemName: "pencil")) { _ in self?.parent.rename(entry) },
                    UIAction(title: "Dismiss from Activity", image: UIImage(systemName: "checkmark")) { _ in self?.parent.dismiss(entry) }
                ]
                if !entry.chat.isMainChatterboxThread {
                    items += [
                        UIAction(title: "Archive", image: UIImage(systemName: "archivebox")) { _ in self?.parent.archive(entry) },
                        UIAction(title: "Delete", image: UIImage(systemName: "trash"), attributes: .destructive) { _ in self?.parent.delete(entry) }
                    ]
                }
                return UIMenu(children: items)
            }
        }
        /// Swiping left clears the row from Activity: all the way, or partway and tap Dismiss.
        func tableView(_ tableView: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
            let entry = parent.entries[indexPath.row]
            guard !parent.busy.contains(busyKey(entry)) else { return nil }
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
            guard !parent.busy.contains(busyKey(entry)), !entry.chat.isMainChatterboxThread else { return nil }
            let archive = UIContextualAction(style: .normal, title: "Archive") { [weak self] _, _, done in
                done(true)
                tableView.setEditing(false, animated: false)
                DispatchQueue.main.async { self?.parent.archive(entry) }
            }
            archive.backgroundColor = .systemOrange
            let delete = UIContextualAction(style: .normal, title: "Delete") { [weak self] _, _, done in
                done(true)
                tableView.setEditing(false, animated: false)
                DispatchQueue.main.async { self?.parent.delete(entry) }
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
