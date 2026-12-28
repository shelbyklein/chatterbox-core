#if os(macOS) && !CHATTERBOX_HEADLESS
import Foundation

/// A Space's main thread in the Mac app (SpaceMain, plans/space-main-thread.md): which one it is
/// across both Macs, what opening a Space does, and the questions asked before Start Fresh and
/// archiving one.
@MainActor extension AppModel {
    /// What a Space's main thread is, wherever it lives.
    enum SpaceMainThread {
        case here(ChatSession)
        /// On the other Mac, from its list of threads.
        case otherMac(ThreadListing)

        var id: UUID {
            switch self {
            case .here(let session): session.id
            case .otherMac(let row): row.chat
            }
        }
    }

    /// What opening a Space does (the plan's table).
    enum SpaceOpening: Equatable {
        case main(UUID)
        case otherMac(UUID)
        /// Threads, none of them main: they're listed, with a row to choose one.
        case choose
        /// No threads: a new chat, main from its first message.
        case new
        /// Not a Space that can have one (a Studio): only its threads are listed.
        case list
    }

    /// The main thread of the Space at `folder`: the newest mark on either Mac, or the chat
    /// opened there that becomes it with its first message.
    func spaceMain(of folder: String, peers: [ThreadListing]) -> SpaceMainThread? {
        let hubs = activeHubs, folder = RuntimePaths.normalize(folder)
        let here = SpaceMain.main(of: folder, in: sessions, hubs: hubs)
        let there = Self.peerMain(of: folder, in: peers, hubs: hubs)
        if let there, let since = there.place?.mainSince, since > here?.record.mainSince ?? .distantPast { return .otherMac(there) }
        if let here { return .here(here) }
        return sessions.first { $0.record.mainPending == true && SpaceMain.space(of: $0.record, hubs: hubs)?.folder == folder }.map { .here($0) }
    }

    static func peerMain(of folder: String, in peers: [ThreadListing], hubs: [Hub]) -> ThreadListing? {
        peers.filter { row in
            guard row.place?.mainSince != nil, let local = row.place?.localFolder else { return false }
            return SpaceMain.space(containing: local, hubs: hubs)?.folder == folder
        }.max { ($0.place?.mainSince ?? .distantPast) < ($1.place?.mainSince ?? .distantPast) }
    }

    /// The Space `session` is the main thread of (or will be, from its first message).
    func mainSpace(of session: ChatSession) -> SpaceMain.Space? {
        guard session.record.mainSince != nil || session.record.mainPending == true else { return nil }
        return SpaceMain.space(of: session.record, hubs: activeHubs)
    }

    func canBeMain(_ session: ChatSession) -> Bool { SpaceMain.space(of: session.record, hubs: activeHubs) != nil }

    /// `hasThreads`: whether either Mac has a thread there, whatever the list is filtered to.
    func opening(_ folder: String?, hasThreads: Bool, peers: [ThreadListing]) -> SpaceOpening {
        guard let folder, SpaceMain.space(containing: folder, hubs: activeHubs) != nil else { return .list }
        switch spaceMain(of: folder, peers: peers) {
        case .here(let session): return .main(session.id)
        case .otherMac(let row): return .otherMac(row.chat)
        case nil: return hasThreads ? .choose : .new
        }
    }

    /// A chat in a Space without any, named after it. The service makes it the main thread with
    /// its first message; until then, opening the Space again comes back to it.
    @discardableResult func newMainChat(in hub: Hub, folder: String, name: String) -> ChatSession {
        let session = newChat(in: hub, spaceFolder: folder)
        session.setTitle(name)
        session.record.mainPending = true
        session.onChange?(session)
        return session
    }

    /// Make Main Thread / Stop Being Main Thread.
    func setMain(_ session: ChatSession, _ on: Bool) {
        guard RuntimeClient.usesDaemon else {
            do { try SpaceMain.set(session, on, in: sessions, hubs: activeHubs, peer: nil) }
            catch { spaceProblem = error.localizedDescription }
            return
        }
        spaceRequest("setMain", ["chatID": .string(session.id.uuidString), "main": .bool(on)])
    }

    func startFresh(_ session: ChatSession, anyway: Bool = false) {
        spaceRequest("startFresh", ["chatID": .string(session.id.uuidString), "anyway": .bool(anyway)])
    }

    func cancelFresh(_ session: ChatSession) {
        spaceRequest("startFresh", ["chatID": .string(session.id.uuidString), "cancel": true])
    }

    private func spaceRequest(_ op: String, _ body: [String: JSON]) {
        Task {
            do { _ = try await RuntimeClient.shared.request(op, body: .object(body)) }
            catch { spaceProblem = error.localizedDescription }
        }
    }

    /// Archive from a button or menu: a Space's main thread asks first, since Start Fresh is
    /// usually what's wanted. Every other thread is archived right away.
    func askArchive(_ session: ChatSession) {
        if session.record.mainSince != nil, session.hasMessages, mainSpace(of: session) != nil { archivingMain = session }
        else { archive(session) }
    }

    /// Two Macs can each have marked a thread while apart. The newest wins, and each Mac takes
    /// the mark off its own when it hears of a newer one.
    func dropStaleMains(peers: [ThreadListing]) {
        guard peers.contains(where: { $0.place?.mainSince != nil }) else { return }
        let hubs = activeHubs
        for session in sessions {
            guard let since = session.record.mainSince, let space = SpaceMain.markedSpace(of: session.record, hubs: hubs),
                  let newer = Self.peerMain(of: space.folder, in: peers, hubs: hubs)?.place?.mainSince, newer > since else { continue }
            setMain(session, false)
        }
    }

    /// The open thread was started fresh: go to the one that took over, once it's in the list.
    func followHandOver(to id: UUID) {
        if sessions.contains(where: { $0.id == id }) {
            followWhenListed = nil
            selectedID = id
        } else { followWhenListed = id }
    }
}
#endif
