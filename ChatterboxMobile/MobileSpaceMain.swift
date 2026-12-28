import SwiftUI

/// A Space's main thread on the phone (plans/space-main-thread.md): the Mac's rules and routes;
/// here, which one it is across the paired Macs, and the questions about it.
extension MobileStore {
    /// Make Main Thread / Stop Being Main Thread. Marking also takes the mark off the other
    /// paired Macs' thread in that Space: the phone reaches them all, a Mac only knows its own.
    func setSpaceMain(_ chat: UUID, _ main: Bool) async throws {
        let body = try JSONEncoder().encode(Companion.MainThreadRequest(main: main))
        let _: Companion.ChatDetail = try await call("/v1/chats/\(chat.uuidString)/main", method: "POST", body: body)
        await loadChats(force: true)
        await loadHubs(force: true)
        guard main, let space = hubList?.hubs.lazy.filter({ !$0.isPlaybookView }).flatMap(\.spaces).first(where: { $0.mainID == chat }) else { return }
        let key = HostedHub.spaceKey(space)
        for mac in hosts?.paired ?? [] where mac !== self {
            let old = mac.hubList?.hubs.lazy.filter { !$0.isPlaybookView }.flatMap(\.spaces).first { HostedHub.spaceKey($0) == key && $0.mainSince != nil }
            // One that's away takes its own off when it next hears of the newer mark.
            if let id = old?.mainID { try? await mac.setSpaceMain(id, false) }
        }
    }

    func startFresh(_ chat: UUID, anyway: Bool = false, cancel: Bool = false) async throws {
        let body = try JSONEncoder().encode(Companion.FreshStartRequest(anyway: anyway ? true : nil, cancel: cancel ? true : nil))
        let _: Companion.ChatDetail = try await call("/v1/chats/\(chat.uuidString)/fresh", method: "POST", body: body)
        await loadChats(force: true)
        await loadHubs(force: true)
    }
}

/// A Space's main thread and the Mac it's on. `chat` is nil for one the Mac doesn't list yet (a
/// new chat nothing was written in).
struct HostedMain {
    let owner: MobileStore
    let id: UUID
    let since: Date?
    let chat: Companion.ChatSummary?
    var threadID: ThreadListing.ID { .init(computer: owner.computerKey, chat: id) }
}

/// Something to ask about a main thread before doing it.
struct MobileMainRequest: Identifiable {
    enum Kind { case archive, fresh }
    let kind: Kind
    let chat: Companion.ChatSummary
    let owner: MobileStore
    var id: String { "\(kind)-\(chat.id)" }
}

struct MobileMainDialogs: ViewModifier {
    @Binding var request: MobileMainRequest?
    /// Archives it the way the page that asked does.
    let archive: (Companion.ChatSummary, MobileStore) -> Void
    var changed: () -> Void = {}
    @Binding var problem: String?

    func body(content: Content) -> some View {
        content
            .alert(title, isPresented: Binding(get: { request != nil }, set: { if !$0 { request = nil } }), presenting: request) { asked in
                Button(asked.kind == .archive ? "Start Fresh Instead" : "Start Fresh") { start(asked) }
                if asked.kind == .archive {
                    Button("Archive", role: .destructive) { archive(asked.chat, asked.owner) }
                }
                Button("Cancel", role: .cancel) {}
            } message: { asked in
                Text(asked.kind == .archive
                     ? "Archiving leaves the Space without a main thread. Start Fresh archives this one too, but first saves where things stand and puts a new main thread in its place."
                     : "It first brings STATUS.md up to date, which takes one reply. Then a new main thread picks up from the Space\u{2019}s files, and this one moves to Archived with its history.")
            }
            .alert("Main thread", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
                Button("OK", role: .cancel) { problem = nil }
            } message: { Text(problem ?? "") }
    }

    private var title: String {
        guard let request else { return "Main thread" }
        return request.kind == .archive ? "Archive \(request.chat.spaceName ?? "this Space")\u{2019}s main thread?" : "Start \u{201C}\(request.chat.title)\u{201D} fresh?"
    }

    private func start(_ asked: MobileMainRequest) {
        Task {
            do { try await asked.owner.startFresh(asked.chat.id); changed() }
            catch { problem = error.localizedDescription }
        }
    }
}

/// The main thread choices in a thread's menu.
struct MobileMainMenu: View {
    let chat: Companion.ChatSummary
    let owner: MobileStore
    let ask: (MobileMainRequest) -> Void
    let set: (Bool) -> Void

    var body: some View {
        if chat.isSpaceMain {
            Button { ask(.init(kind: .fresh, chat: chat, owner: owner)) } label: { Label("Start Fresh\u{2026}", systemImage: "arrow.counterclockwise") }
                .disabled(chat.isRunning || (chat.freshStart != nil && chat.freshStart?.failed == nil))
                .accessibilityIdentifier("menu-start-fresh")
            Button { set(false) } label: { Label("Stop Being Main Thread", systemImage: "star.slash") }
                .accessibilityIdentifier("menu-stop-main")
        } else if chat.canBeMain == true {
            Button { set(true) } label: { Label("Make Main Thread", systemImage: "star") }
                .accessibilityIdentifier("menu-make-main")
        }
    }
}

/// A Start Fresh that's running, or why it stopped and what to do. Over the open chat.
struct MobileFreshNotice: View {
    let fresh: Companion.FreshStartState
    let act: (_ anyway: Bool, _ cancel: Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                if let why = fresh.failed {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text("Nothing was changed. " + why)
                } else {
                    ProgressView().controlSize(.small)
                    Text("Starting fresh: bringing STATUS.md up to date first.")
                }
            }
            .font(.footnote)
            .fixedSize(horizontal: false, vertical: true)
            if fresh.failed != nil {
                Button("Start Anyway with the Current STATUS.md") { act(true, false) }
                    .accessibilityIdentifier("fresh-anyway")
                HStack(spacing: 10) {
                    Button("Try Again") { act(false, false) }.accessibilityIdentifier("fresh-retry")
                    Button("Not Now") { act(false, true) }.accessibilityIdentifier("fresh-cancel")
                }
            }
        }
        .buttonStyle(.bordered)
        .font(.footnote.weight(.medium))
        .padding(.horizontal, 16).padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.bar)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("fresh-notice")
    }
}
