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

    @MainActor static func groups(_ hosts: [MobileStore], search: String, sort: ChatListView.Sort, projectsOnly: Bool = false) -> [Section] {
        let words = search.split(whereSeparator: \.isWhitespace).map(String.init)
        var result: [Self] = []
        for owner in hosts {
            var seen = Set<UUID>()
            let nonAgentGroups = (owner.chatList?.groups ?? []).filter { $0.kind != .agents }.flatMap(\.chats)
            let extras = owner.chatList?.directoryExtras ?? []
            let chats = (nonAgentGroups + extras).filter { $0.agentID == nil && seen.insert($0.id).inserted }
            let projectIDs = Set((owner.chatList?.groups ?? []).filter { $0.kind == .projects }.flatMap(\.chats).map(\.id))
            let studio = Set((owner.chatList?.groups ?? []).filter { $0.kind == .studio }.flatMap(\.chats).map(\.id))
            for family in ChatListView.families(chats) {
                if projectsOnly && !projectIDs.contains(family.parent.id) { continue }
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
