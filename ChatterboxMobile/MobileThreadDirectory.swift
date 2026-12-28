import SwiftUI

extension MobileStore {
    nonisolated var computerKey: String { hostID?.uuidString ?? "primary" }
    var defaultComputerLabel: String {
        let name = connection?.macName ?? "Mac"
        if name.localizedCaseInsensitiveContains("Mac Studio") { return "Mac Studio" }
        if name.localizedCaseInsensitiveContains("MacBook") { return "MacBook" }
        return name
    }
    var computerLabel: String {
        ComputerNames.shared.displayName(for: computerKey, fallback: defaultComputerLabel)
    }
    var computerFullDisplayName: String {
        ComputerNames.shared.displayName(for: computerKey, fallback: connection?.macName ?? "Mac")
    }
    var directoryChats: [Companion.ChatSummary] {
        guard let chatList else { return [] }
        return chatList.groups.flatMap(\.chats) + (chatList.directoryExtras ?? [])
    }
}

/// Group children only within their own Mac. The two hosts can have the same UUIDs.
struct HostedChatFamily: Identifiable {
    let id: ThreadListing.ID
    let owner: MobileStore
    let family: ChatListView.Family
    let thumbnail: Bool
    let date: Date

    /// `kind` keeps the families whose parent is in that kind of group (the Mac's own grouping);
    /// nil keeps every family. Families are made from every session first: a Hub thread's
    /// sidequest can be filed under Chats, and belongs with its parent, not on its own.
    @MainActor static func groups(_ hosts: [MobileStore], search: String, sort: ChatListView.Sort, kind: Companion.ChatGroup.Kind? = nil) -> [Section] {
        let words = search.split(whereSeparator: \.isWhitespace).map(String.init)
        var result: [Self] = []
        for owner in hosts {
            var seen = Set<UUID>()
            let nonAgentGroups = (owner.chatList?.groups ?? []).filter { $0.kind != .agents }.flatMap(\.chats)
            let extras = kind == .chats ? [] : owner.chatList?.directoryExtras ?? []
            let chats = (nonAgentGroups + extras).filter { $0.agentID == nil && seen.insert($0.id).inserted }
            let kept = kind.map { kind in
                Set((owner.chatList?.groups ?? []).filter { $0.kind == kind }.flatMap(\.chats).map(\.id))
            }
            let studio = Set((owner.chatList?.groups ?? []).filter { $0.kind == .studio }.flatMap(\.chats).map(\.id))
            for family in ChatListView.families(chats) {
                if let kept, !kept.contains(family.parent.id) { continue }
                let members = [family.parent] + family.children
                if !words.isEmpty {
                    let text = members.flatMap { [$0.title, $0.project ?? "", $0.subtitle ?? "", $0.displayBackend] }
                        .joined(separator: " ") + " " + owner.computerLabel
                    guard words.allSatisfy({ text.localizedStandardContains($0) }) else { continue }
                }
                let id = ThreadListing.ID(computer: owner.computerKey, chat: family.id)
                result.append(Self(id: id, owner: owner, family: family, thumbnail: studio.contains(family.id),
                                   date: members.map(\.updatedAt).max() ?? family.parent.updatedAt))
            }
        }
        result.sort { a, b in
            let x = a.family.parent, y = b.family.parent
            switch sort {
            case .active:
                let lhs = (x.turnsToday ?? 0, x.turnsThisWeek ?? 0, x.turnsPerDay ?? 0)
                let rhs = (y.turnsToday ?? 0, y.turnsThisWeek ?? 0, y.turnsPerDay ?? 0)
                if lhs != rhs { return lhs > rhs }
            case .name, .tag:
                let order = (x.project ?? x.title).localizedStandardCompare(y.project ?? y.title)
                if order != .orderedSame { return order == .orderedAscending }
            case .recent: break
            }
            if a.date != b.date { return a.date > b.date }
            if a.id.computer != b.id.computer { return a.id.computer < b.id.computer }
            return a.id.chat.uuidString < b.id.chat.uuidString
        }
        guard !result.isEmpty else { return [] }
        guard sort == .tag else { return [Section(id: "", families: result)] }
        var buckets: [String: [Self]] = [:]
        for item in result {
            let tags = Set(item.family.parent.tags ?? [])
            for tag in tags.isEmpty ? ["Untagged"] : tags { buckets[tag, default: []].append(item) }
        }
        return buckets.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            .map { Section(id: $0, families: buckets[$0] ?? []) }
    }

    struct Section: Identifiable {
        let id: String
        let families: [HostedChatFamily]
    }
}

/// A thread and the Mac it's on.
struct HostedThread: Identifiable {
    let owner: MobileStore
    let chat: Companion.ChatSummary
    var id: ThreadListing.ID { .init(computer: owner.computerKey, chat: chat.id) }
}

/// One Hub with every paired Mac's threads. Hubs sync, so both Macs have the same Hub IDs; their
/// Spaces match by folder under the home folder, which differs between Macs.
struct HostedHub: Identifiable {
    /// The Mac whose copy names the Hub, and that its guides and new threads go to: the one in
    /// use, or another when only that one has the Hub.
    let owner: MobileStore
    var hub: Companion.HubSummary
    var threads: [HostedThread]
    /// By the ID of the Space in `hub`.
    var spaceThreads: [String: [HostedThread]]
    /// Spaces only another Mac has so far.
    var spaceOwners: [String: MobileStore]
    /// Each Space's main thread, by the Space's ID: of several Macs' marks, the newest.
    var mains: [String: HostedMain] = [:]
    /// Spaces on a Mac that knows about main threads.
    var mainSpaces: Set<String> = []
    var id: UUID { hub.id }

    func threads(in space: Companion.HubSpaceSummary) -> [HostedThread] { spaceThreads[space.id] ?? [] }
    func owner(of space: Companion.HubSpaceSummary) -> MobileStore { spaceOwners[space.id] ?? owner }

    /// "/Users/someone/Chatterbox/Hubs/SKD/agency" without the home folder.
    static func spaceKey(_ space: Companion.HubSpaceSummary) -> String {
        guard let folder = space.folder else { return space.name.lowercased() }
        let parts = folder.split(separator: "/", omittingEmptySubsequences: true)
        return (parts.first?.lowercased() == "users" ? parts.dropFirst(2) : parts[...]).joined(separator: "/").lowercased()
    }

    /// `stores` with the Mac in use first.
    @MainActor static func merge(_ stores: [MobileStore]) -> [HostedHub] {
        var merged: [HostedHub] = []
        var places: [UUID: Int] = [:]
        for owner in stores {
            let chats = owner.chatList?.groups.flatMap(\.chats) ?? []
            let byID = Dictionary(chats.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let byHub = Dictionary(grouping: chats.filter { $0.hubID != nil && $0.agentID == nil }, by: { $0.hubID! })
            for hub in owner.hubList?.hubs ?? [] {
                var seen: Set<UUID> = []
                var threads = hub.threadIDs.compactMap { id in seen.insert(id).inserted ? byID[id] : nil }
                // Also catch any newly created threads whose hubID matches before /v1/hubs catches up.
                if !hub.isPlaybookView {
                    threads += (byHub[hub.id] ?? []).filter { seen.insert($0.id).inserted }
                }
                let index: Int
                if let known = places[hub.id] { index = known } else {
                    index = merged.count
                    places[hub.id] = index
                    var copy = hub
                    copy.spaces = []
                    merged.append(.init(owner: owner, hub: copy, threads: [], spaceThreads: [:], spaceOwners: [:]))
                }
                merged[index].threads += threads.map { HostedThread(owner: owner, chat: $0) }
                for space in hub.spaces {
                    let key = spaceKey(space)
                    let match = merged[index].hub.spaces.first { spaceKey($0) == key }
                    if match == nil {
                        merged[index].hub.spaces.append(space)
                        if owner !== merged[index].owner { merged[index].spaceOwners[space.id] = owner }
                    }
                    merged[index].spaceThreads[(match ?? space).id, default: []] += space.threadIDs
                        .compactMap { byID[$0] }.map { HostedThread(owner: owner, chat: $0) }
                    let id = (match ?? space).id
                    if space.hasMainThreads == true { merged[index].mainSpaces.insert(id) }
                    if let main = space.mainID {
                        let found = HostedMain(owner: owner, id: main, since: space.mainSince, chat: byID[main])
                        if let known = merged[index].mains[id], known.since ?? .distantPast >= found.since ?? .distantPast { continue }
                        merged[index].mains[id] = found
                    }
                }
            }
        }
        return merged
    }

    /// Families of threads, each within its own Mac. One Mac's keep the order it sent; several
    /// Macs' go needs-you, working, then newest, the order each Mac uses.
    @MainActor static func families(_ threads: [HostedThread]) -> [HostedChatFamily] {
        var order: [MobileStore] = []
        for thread in threads where !order.contains(where: { $0 === thread.owner }) { order.append(thread.owner) }
        let all = order.flatMap { owner in
            var chats = threads.filter { $0.owner === owner }.map(\.chat)
            // Its sidequests too: the Mac files those under Chats, which leaves them to the Hub.
            let listed = Set(chats.map(\.id)), everyChat = owner.chatList?.groups.flatMap(\.chats) ?? []
            let byID = Dictionary(everyChat.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            var added = listed
            chats += everyChat.filter { chat in
                guard let root = ChatListView.nestingParent(chat, in: byID), listed.contains(root) else { return false }
                return added.insert(chat.id).inserted
            }
            return ChatListView.families(chats).map { family in
                HostedChatFamily(id: .init(computer: owner.computerKey, chat: family.id), owner: owner, family: family,
                                 thumbnail: false, date: family.parent.updatedAt)
            }
        }
        guard order.count > 1 else { return all }
        func rank(_ item: HostedChatFamily) -> Int { item.family.parent.isWaitingOnYou ? 0 : item.family.parent.isRunning ? 1 : 2 }
        return all.sorted { a, b in
            if rank(a) != rank(b) { return rank(a) < rank(b) }
            if a.date != b.date { return a.date > b.date }
            return a.id.computer != b.id.computer ? a.id.computer < b.id.computer : a.id.chat.uuidString < b.id.chat.uuidString
        }
    }
}
