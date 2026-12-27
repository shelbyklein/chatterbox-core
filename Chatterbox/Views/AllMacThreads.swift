#if os(macOS) && !CHATTERBOX_HEADLESS
import SwiftUI

/// Keep the provider's original ID for actions, but use both IDs in SwiftUI.
/// A peer summary must never become a local ChatSession or a local drag payload.
enum MacChatEntry: Identifiable {
    case local(ChatSession)
    case peer(ThreadListing)

    var id: ThreadListing.ID {
        switch self {
        case .local(let chat): .init(computer: Flavor.localComputer, chat: chat.id)
        case .peer(let row): row.id
        }
    }

    @MainActor var isWaitingOnYou: Bool {
        switch self {
        case .local(let chat): chat.isWaitingOnYou
        case .peer(let row): row.waiting
        }
    }

    /// Preserve local pin and manual ordering. Interleave summaries in the selected sort.
    @MainActor static func merge(_ local: [ChatSession], _ peers: [ThreadListing],
                                 sort: ProjectSort, fixed: Set<UUID>) -> [Self] {
        guard !peers.isEmpty else { return local.map(Self.local) }
        func before(_ a: ThreadListing, _ b: ThreadListing) -> Bool {
            switch sort {
            case .name: return a.title.localizedStandardCompare(b.title) == .orderedAscending
            case .stalest: return a.date < b.date
            case .recent, .active: return a.date > b.date
            }
        }
        var rest = peers.sorted(by: before)[...]
        var rows: [Self] = []
        for chat in local {
            if !fixed.contains(chat.id) {
                while let peer = rest.first {
                    let earlier: Bool
                    switch sort {
                    case .name: earlier = peer.title.localizedStandardCompare(chat.title) == .orderedAscending
                    case .stalest: earlier = peer.date < chat.lastActivity
                    case .recent: earlier = peer.date > chat.lastActivity
                    case .active: earlier = peer.running && !chat.isRunning
                    }
                    guard earlier else { break }
                    rows.append(.peer(peer))
                    rest.removeFirst()
                }
            }
            rows.append(.local(chat))
        }
        return rows + rest.map(Self.peer)
    }
}

/// The other Mac's threads in a Hub, by the place its service gives them. Hubs are the same on
/// both Macs (same IDs); Spaces match by their folder under the home folder.
enum PeerHubThreads {
    struct Entry: Identifiable {
        let row: ThreadListing
        /// The Space's key, or "hub" for the Hub itself.
        let space: String
        var id: ThreadListing.ID { row.id }
    }

    static func entries(_ directory: [ThreadListing], in hub: Hub, spaces: [(key: String, folder: String)]) -> [Entry] {
        let spaces = spaces.map { ($0.key, RuntimePaths.normalize($0.folder)) }
        return directory.compactMap { row in
            guard row.agentID == nil, let place = row.place, place.nested != true else { return nil }
            let folder = place.localFolder.map(RuntimePaths.normalize)
            let space = folder.flatMap { folder in
                spaces.first { $0.1 == folder } ?? spaces.first { folder.hasPrefix($0.1 + "/") }
            }?.0
            guard let key = space ?? (place.hubID == hub.id ? "hub" : nil) else { return nil }
            return Entry(row: row, space: key)
        }
    }
}

/// The other Mac supplies only sidebar metadata. Use the same grid, sizes, model colors,
/// selection and working indicators as native chats, without resolving local files by UUID.
struct PeerChatCell: View {
    let row: ThreadListing
    let card: Bool
    @Environment(AppModel.self) private var model
    @Environment(\.threadCardScale) private var scale
    @Environment(\.threadCardFills) private var fills
    @Environment(\.readerStyle) private var readerStyle
    @AppStorage("sidebarRowSpacing") private var rowSpacing = 0.0
    @State private var hovered = false
    private var client: StudioClient { .shared }
    private var selected: Bool { client.active && client.selected == row.chat }
    private var offline: Bool { client.directoryError != nil || (client.active && client.problem != nil) }

    @ViewBuilder private var status: some View {
        if offline { Image(systemName: "wifi.slash").foregroundStyle(.secondary) }
        else if row.waiting { Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange) }
        else if row.running { ProgressView().controlSize(.mini) }
        else { Text(ShortAge.string(since: row.date)).font(.caption2.monospacedDigit()).foregroundStyle(Color.metadata) }
    }

    private var provider: some View {
        let backend = Backend(rawValue: row.backend) ?? .claude
        let size: CGFloat = card ? 20 * scale : 11
        return Image(backend.iconName).resizable().scaledToFit()
            .frame(width: size, height: size).foregroundStyle(readerStyle.color(for: backend))
    }

    @ViewBuilder private var content: some View {
        if card {
            VStack(alignment: .leading, spacing: 6 * scale) {
                HStack(spacing: 6) { provider.frame(height: 22 * scale); Spacer(minLength: 0); status }
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    ComputerIcon(row.label)
                    Text(row.title).font(.system(size: 12 * scale, weight: .semibold))
                        .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 10 * scale).padding(.top, 9 * scale).padding(.bottom, 11 * scale)
            .frame(maxWidth: .infinity, minHeight: 68 * scale, maxHeight: fills ? .infinity : nil, alignment: .topLeading)
        } else {
            HStack(spacing: 6) {
                ComputerIcon(row.label)
                provider
                Text(row.title).lineLimit(1)
                Spacer(minLength: 0)
                status
            }.padding(.vertical, rowSpacing / 2 + 3).padding(.horizontal, 6)
        }

    }

    private var fill: Color {
        if selected { return SessionMarks.selectedFill }
        return Color.primary.opacity(hovered ? 0.10 : card ? 0.055 : 0)
    }

    var body: some View {
        Button {
            client.openFromDirectory(row.chat)
            if client.active { model.selectedID = nil }
        } label: {
            content
            .background(fill, in: RoundedRectangle(cornerRadius: card ? 12 : 7))
            .overlay {
                if card {
                    RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(Color.primary.opacity(hovered ? 0.28 : 0.12))
                }
            }
            .needsYouBar(row.waiting && !offline)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(offline ? 0.3 : 1)
        .onHover { hovered = $0 }
        .help(row.title + " · " + ComputerNames.shared.displayName(for: row.label, fallback: row.label))
        .accessibilityLabel(row.title + ", " + ComputerNames.shared.displayName(for: row.label, fallback: row.label))
        .accessibilityValue(offline ? "Offline" : row.waiting ? "Needs you" : row.running ? "Working" : "Idle")
        .accessibilityIdentifier("computer-thread-" + row.computer + "-" + row.chat.uuidString)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct ChatDirectoryRefresh: ViewModifier {
    let visible: Bool
    @Environment(\.scenePhase) private var phase
    func body(content: Content) -> some View {
        let client = StudioClient.shared
        content.task(id: "\(visible)-\(phase)-\(client.active)") {
            guard visible, !client.active, !RuntimePaths.isIsolatedDataDir else { return }
            var offlineDelay = 5
            while !Task.isCancelled && !client.active {
                await client.refreshDirectory()
                let delay: Int
                if client.directoryError != nil {
                    delay = offlineDelay
                    offlineDelay = offlineDelay < 15 ? 15 : min(60, offlineDelay * 2)
                } else {
                    offlineDelay = 5
                    delay = phase == .active ? 5 : 20
                }
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            }
        }
    }
}
#endif
