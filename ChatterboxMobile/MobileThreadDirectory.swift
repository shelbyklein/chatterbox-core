import SwiftUI

extension MobileStore {
    var computerKey: String { hostID?.uuidString ?? "primary" }
    var computerLabel: String {
        let name = connection?.macName ?? "Mac"
        if name.localizedCaseInsensitiveContains("Mac Studio") { return "Mac Studio" }
        if name.localizedCaseInsensitiveContains("MacBook") { return "MacBook" }
        return name
    }
    var directoryChats: [Companion.ChatSummary] {
        guard let chatList else { return [] }
        return chatList.groups.flatMap(\.chats) + (chatList.directoryExtras ?? [])
    }
}

struct MobileThreadDirectory: View {
    let hosts: MobileHosts
    let search: String
    let selection: UUID?
    let visible: Bool
    let open: (Companion.ChatSummary) -> Void
    @Environment(\.listSearchField) private var listSearchField

    var body: some View {
        let computers = hosts.paired
        let current = hosts.active
        let listings = ThreadListing.sorted(computers.map { mac in
            mac.directoryChats.map { chat in
                ThreadListing(computer: mac.computerKey, label: mac.computerLabel, chat: chat.id,
                              title: chat.title, backend: chat.displayBackend, date: chat.updatedAt,
                              running: chat.isRunning, waiting: chat.isWaitingOnYou)
            }
        }, matching: search)
        ScrollView {
            LazyVStack(spacing: 7) {
                if let listSearchField { listSearchField }
                ForEach(computers, id: \.computerKey) { mac in
                    if mac.problem != nil {
                        Label(mac.computerLabel + " offline · Last known threads", systemImage: "wifi.slash")
                            .font(.caption).foregroundStyle(.secondary).frame(maxWidth:.infinity, alignment:.leading)
                    } else if !mac.hasRefreshedChats {
                        Text("Connecting to " + mac.computerLabel + "…").font(.caption).foregroundStyle(.secondary)
                    }
                }
                ForEach(listings) { thread in
                    let owner = computers.first { $0.computerKey == thread.computer }
                    DirectoryRow(row: thread, selected: owner === current && selection == thread.chat,
                                 offline: owner?.problem != nil) {
                        guard let owner, owner.isPaired, hosts.active === current,
                              let item = owner.directoryChats.first(where: { $0.id == thread.chat }) else { return }
                        if owner === current { open(item) }
                        else {
                            owner.pendingChat = item.id
                            hosts.select(owner)
                        }
                    }
                }
                if listings.isEmpty && !search.isEmpty { ContentUnavailableView.search(text: search) }
            }.padding(.horizontal, 14).padding(.vertical, 8)
        }
        .task(id: visible) {
            guard visible else { return }
            while !Task.isCancelled {
                for mac in hosts.paired where mac !== hosts.active {
                    await mac.refreshDirectory()
                }
                do { try await Task.sleep(for: .seconds(6)) } catch { return }
            }
        }
    }
}
