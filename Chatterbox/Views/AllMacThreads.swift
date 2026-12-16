#if os(macOS) && !CHATTERBOX_HEADLESS
import SwiftUI

/// Keep the same navigation on screen when opening the other Mac's transcript.
/// Local sessions retain their native composer, tools and attachment handling.
struct AllMacThreads: View {
    let model: AppModel
    @Bindable var client: StudioClient
    @Binding var search: String
    @Environment(\.scenePhase) private var phase

    private var local: [ThreadListing] {
        model.activeSessions.map { chat in
            ThreadListing(computer: Flavor.localComputer, label: Flavor.localComputer, chat: chat.id,
                          title: chat.title, backend: chat.record.backend.rawValue, date: chat.record.updatedAt,
                          running: chat.isRunning, waiting: chat.isWaitingOnYou)
        }
    }

    private func open(_ row: ThreadListing) {
        if row.computer == Flavor.localComputer {
            guard let session = model.activeSessions.first(where: { $0.id == row.chat }) else { return }
            if client.active { client.leave() }
            model.selectedID = session.id
            model.showingHome = false
            model.showingActivity = false
            model.showingHubs = false
            model.showingChatsSidebar = true
            model.showingAgentsSidebar = false
            model.studioSidebarID = nil
        } else {
            client.openFromDirectory(row.chat)
        }
    }

    var body: some View {
        let entries = ThreadListing.sorted([local, client.directory], matching: search)
        let activeComputer = client.active ? Flavor.otherComputer : Flavor.localComputer
        let selected = client.active ? client.selected : model.selectedID
        VStack(spacing: 10) {
            HStack {
                Text("All Threads").font(.headline)
                Spacer()
                Button {
                    client.combined = false
                } label: {
                    Image(systemName: "folder")
                }.accessibilityLabel("Browse " + activeComputer).help("Browse " + activeComputer)
                Button { model.askNewChat() } label: {
                    Image(systemName:"square.and.pencil")
                }.accessibilityLabel("New Chat").help("New Chat")
            }.buttonStyle(.borderless)
            HStack {
                Image(systemName:"magnifyingglass").foregroundStyle(.secondary)
                TextField("Search both Macs", text:$search).textFieldStyle(.plain)
                    .accessibilityIdentifier("sidebar-search")
                if !search.isEmpty {
                    Button { search = "" } label: { Image(systemName:"xmark.circle.fill") }
                        .buttonStyle(.plain).accessibilityLabel("Clear search")
                }
            }.padding(9).background(Color.primary.opacity(0.055), in:RoundedRectangle(cornerRadius:10))
            if let problem = client.directoryError {
                Label(Flavor.otherComputer + " offline · Last known threads", systemImage:"wifi.slash")
                    .font(.caption).foregroundStyle(.secondary).help(problem)
                    .frame(maxWidth:.infinity,alignment:.leading)
            }
            ScrollView {
                LazyVStack(spacing:6) {
                    ForEach(entries) { row in
                        DirectoryRow(row:row, selected:activeComputer == row.computer && selected == row.chat,
                                     offline:row.computer != Flavor.localComputer && client.directoryError != nil) {
                            open(row)
                        }
                    }
                    if entries.isEmpty { Text(search.isEmpty ? "No threads" : "No matching threads").foregroundStyle(.secondary).padding() }
                }
            }.accessibilityIdentifier("all-mac-threads")
        }
        .padding(.horizontal, 12).padding(.top, 13)
        .task(id: phase) {
            // The remote transcript polls the same link while selected.
            guard !client.active, !RuntimePaths.isIsolatedDataDir else { return }
            while !Task.isCancelled && !client.active {
                await client.refreshDirectory()
                do { try await Task.sleep(for: .seconds(phase == .active ? 5 : 20)) } catch { return }
            }
        }
    }
}
#endif
