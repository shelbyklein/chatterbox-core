import CryptoKit
import Foundation

/// A Space's main thread (plans/space-main-thread.md): the one ordinary thread that carries the
/// Space's work, which opening the Space goes to and news about it is sent to.
///
/// The mark is a date on the thread (`ConversationRecord.mainSince`), not a pointer in Hubs.json:
/// Hubs sync between Macs, threads don't. Of several marked threads in a Space (one marked on
/// each Mac while they couldn't reach each other), the newest is the main one.
extension ConversationRecord {
    /// Whether this kind of thread can be a Space's main one: open, on its own (not inside
    /// another thread's card), and nobody's Agent or routine. It must also be in a Space.
    var canBeMain: Bool {
        archivedAt == nil && sidechatOf == nil && sidequestOf == nil && workOf == nil && worktreeOf == nil
            && automationID == nil && agentID == nil && studioID == nil
    }
    /// The folder that says which Space the thread is in.
    var spacePath: String? { threadFolder ?? projectFolder }
}

/// Start Fresh, in progress on a main thread: it was asked to bring STATUS.md up to date, and a
/// new thread takes over once it has. `failed` says why it didn't, until it's tried again or dropped.
struct FreshStart: Codable, Equatable {
    var askedAt: Date
    var failed: String?
}

@MainActor enum SpaceMain {
    struct Space: Equatable {
        var hub: Hub
        var spoke: HubSpoke
        var folder: String { spoke.normalizedTarget }
        @MainActor var name: String { SpaceMain.name(of: spoke) }
        var statusFile: String { SpaceStatus.file(in: folder) }
    }

    /// What a thread is to its Space, for the agent's instructions (Prompts.spaceNote).
    struct Role: Equatable {
        var isMain: Bool
        var name: String
        var folder: String
    }

    /// Every session this process has, for `role(of:)`; the service and the app set it.
    static var sessions: (() -> [ChatSession])?

    /// The Space `folder` is in: the closest one, when Spaces are nested.
    static func space(containing folder: String, hubs: [Hub]) -> Space? {
        let path = RuntimePaths.normalize(folder)
        var best: Space?
        for hub in hubs where hub.archivedAt == nil && hub.kind == .vertical {
            for spoke in hub.spokes where spoke.kind == .project {
                let target = spoke.normalizedTarget
                guard path == target || path.hasPrefix(target + "/"), target.count > best?.folder.count ?? 0 else { continue }
                best = Space(hub: hub, spoke: spoke)
            }
        }
        return best
    }

    static func space(of record: ConversationRecord, hubs: [Hub]) -> Space? {
        guard record.canBeMain, let path = record.spacePath, let space = space(containing: path, hubs: hubs) else { return nil }
        // A project thread is in the Space whose folder is the project's, not one around it.
        guard record.threadFolder != nil || RuntimePaths.normalize(path) == space.folder else { return nil }
        return space
    }

    /// The Space `record` is marked main in, while it still can be.
    static func markedSpace(of record: ConversationRecord, hubs: [Hub]) -> Space? {
        record.mainSince == nil ? nil : space(of: record, hubs: hubs)
    }

    /// The main thread of the Space at `folder`, of the threads on this Mac.
    static func main(of folder: String, in sessions: [ChatSession], hubs: [Hub]) -> ChatSession? {
        sessions.filter { markedSpace(of: $0.record, hubs: hubs)?.folder == folder }.max { before($0, $1) }
    }

    private static func before(_ a: ChatSession, _ b: ChatSession) -> Bool {
        let x = a.record.mainSince ?? .distantPast, y = b.record.mainSince ?? .distantPast
        return x == y ? a.id.uuidString < b.id.uuidString : x < y
    }

    /// Marks `session` as its Space's main thread (or takes the mark off). Marking takes it off
    /// every other thread of the Space here; the other Mac takes its own off when it hears.
    /// `peer` is when the other Mac's main thread there was marked, so this mark is the newer.
    static func set(_ session: ChatSession, _ on: Bool, in sessions: [ChatSession], hubs: [Hub], peer: Date? = nil) throws {
        guard on else {
            guard session.record.mainSince != nil || session.record.mainPending != nil else { return }
            session.record.mainSince = nil
            session.record.mainPending = nil
            session.record.freshStart = nil
            session.onChange?(session)
            return
        }
        guard session.record.canBeMain else {
            throw RuntimeFailure("Only an open thread of its own can be a Space\u{2019}s main thread, not a Sidechat, worktree, work thread or Agent.")
        }
        guard let space = space(of: session.record, hubs: hubs) else { throw RuntimeFailure("This thread isn\u{2019}t in a Space.") }
        var since = wholeSecond()
        if let peer, peer >= since { since = peer.addingTimeInterval(1) }
        for other in sessions where other.id != session.id && markedSpace(of: other.record, hubs: hubs)?.folder == space.folder {
            if let old = other.record.mainSince, old >= since { since = old.addingTimeInterval(1) }
            other.record.mainSince = nil
            other.record.freshStart = nil
            other.onChange?(other)
        }
        session.record.mainPending = nil
        session.record.mainSince = since
        SpaceStatus.ensure(in: space.folder, name: space.name)
        session.record.statusSeen = SpaceStatus.fingerprint(in: space.folder)
        session.onChange?(session)
    }

    /// Now, as it survives being saved or sent.
    static func wholeSecond() -> Date { Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down)) }

    /// What `session` is to its Space: the main thread, or another one told where the Space keeps
    /// its status. Nil when it's in no Space, or the Space has no main thread on this Mac.
    static func role(of session: ChatSession, hubs: [Hub]) -> Role? {
        let record = session.record
        if record.mainSince != nil || record.mainPending == true, let space = space(of: record, hubs: hubs) {
            let main = main(of: space.folder, in: sessions?() ?? [session], hubs: hubs)
            if main == nil || main?.id == session.id { return Role(isMain: true, name: space.name, folder: space.folder) }
        }
        // Only threads that work in the Space's own folder, and can write there.
        guard record.archivedAt == nil, !record.isReadOnlySidechat, record.sidequestOf == nil, record.agentID == nil, record.automationID == nil,
              record.studioID == nil, record.runOn == nil, let folder = record.boundFolder,
              let space = space(containing: folder, hubs: hubs), let all = sessions?(),
              main(of: space.folder, in: all, hubs: hubs) != nil else { return nil }
        return Role(isMain: false, name: space.name, folder: space.folder)
    }

    /// A Space's name as the app shows it: its own label, a name given in Rename Space, or its folder's.
    static func name(of spoke: HubSpoke) -> String {
        if let label = spoke.trimmedLabel { return label }
        let file = RuntimePaths.data.appendingPathComponent("SpaceNames.json")
        let names = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:]
        let custom = names["project:\(spoke.normalizedTarget)"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return custom.isEmpty ? URL(fileURLWithPath: spoke.normalizedTarget).lastPathComponent : custom
    }

    /// The main threads the other Mac last told this Mac's service about (MainNews.swift). Nil
    /// when it doesn't tell: the MacBook hears of the Studio's from its window's list only.
    @MainActor static var reported: () -> [MainThreadReport]? = { nil }

    /// The other Mac's main thread of the Space at `folder`: what that Mac's service said, or else
    /// the list of its threads this Mac's window last saved. It may be out of date while that Mac
    /// is away.
    @MainActor static func peerMain(of folder: String, hubs: [Hub]) -> (title: String, computer: String, since: Date)? {
        if let reported = reported() {
            return reported.filter { RuntimePaths.normalize(($0.folder as NSString).expandingTildeInPath) == folder }
                .max { $0.since < $1.since }.map { ($0.title, Flavor.otherComputer, $0.since) }
        }
        struct Row: Decodable { var computer: String; var title: String; var place: ThreadPlace? }
        let file = RuntimePaths.data.appendingPathComponent(Flavor.current.directoryCache.lastPathComponent)
        guard let data = try? Data(contentsOf: file), let rows = try? JSONDecoder().decode([Row].self, from: data) else { return nil }
        return rows.compactMap { row -> (title: String, computer: String, since: Date)? in
            guard let since = row.place?.mainSince, let local = row.place?.localFolder,
                  space(containing: local, hubs: hubs)?.folder == folder else { return nil }
            return (row.title, row.computer, since)
        }.max { $0.since < $1.since }
    }
}

/// A Space's `STATUS.md`: where its work stands (CONTEXT.md is its rules and standing facts). The
/// main thread keeps it; it's what lets that thread be started fresh.
enum SpaceStatus {
    static let fileName = "STATUS.md"
    static let maxLines = 150
    static func file(in folder: String) -> String { (folder as NSString).appendingPathComponent(fileName) }

    static func template(name: String) -> String {
        """
        # Status: \(name)

        Where this Space's work stands. The Space's main thread keeps it current; other threads add one line under Recent.

        ## Now

        ## Next

        ## Waiting on

        ## Decisions

        ## Recent

        """
    }

    /// Makes the Space's STATUS.md if there isn't one, and keeps it out of the Space's git
    /// repository. An existing file, whatever wrote it, isn't touched.
    static func ensure(in folder: String, name: String) {
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder, isDirectory: &directory), directory.boolValue else { return }
        let path = file(in: folder)
        // Never over a file that's there, even one made this instant.
        if !FileManager.default.fileExists(atPath: path) {
            guard (try? Data(template(name: name).utf8).write(to: URL(fileURLWithPath: path), options: .withoutOverwriting)) != nil else { return }
        }
        excludeFromGit(folder)
    }

    /// Lists it in the repository's own `info/exclude`, which is never committed, so it can't be
    /// published by accident. `.gitignore` is the project's, and stays as it is.
    static func excludeFromGit(_ folder: String) {
        let fm = FileManager.default
        var root = URL(fileURLWithPath: RuntimePaths.normalize(folder)), below: [String] = []
        while !fm.fileExists(atPath: root.appendingPathComponent(".git").path) {
            guard root.path != "/", root.pathComponents.count > 1 else { return }
            below.insert(root.lastPathComponent, at: 0)
            root.deleteLastPathComponent()
        }
        let dotGit = root.appendingPathComponent(".git")
        var directory: ObjCBool = false
        fm.fileExists(atPath: dotGit.path, isDirectory: &directory)
        var git = dotGit
        if !directory.boolValue {
            // A worktree or submodule: `.git` is a file naming the real one, whose `commondir`
            // (a worktree's) is where info/exclude is read from.
            func path(_ text: String, from base: URL) -> URL {
                let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
                return text.hasPrefix("/") ? URL(fileURLWithPath: text) : base.appendingPathComponent(text).standardizedFileURL
            }
            guard let text = try? String(contentsOf: dotGit, encoding: .utf8), text.hasPrefix("gitdir:") else { return }
            git = path(String(text.dropFirst("gitdir:".count)), from: root)
            if let common = try? String(contentsOf: git.appendingPathComponent("commondir"), encoding: .utf8) { git = path(common, from: git) }
        }
        let line = "/" + (below + [fileName]).joined(separator: "/")
        let info = git.appendingPathComponent("info"), exclude = info.appendingPathComponent("exclude")
        let existing = (try? String(contentsOf: exclude, encoding: .utf8)) ?? ""
        guard !existing.components(separatedBy: .newlines).contains(line) else { return }
        // Something there that can't be read as text is left alone.
        if existing.isEmpty, let size = try? fm.attributesOfItem(atPath: exclude.path)[.size] as? Int, size > 0 { return }
        try? fm.createDirectory(at: info, withIntermediateDirectories: true)
        let start = existing.isEmpty || existing.hasSuffix("\n") ? existing : existing + "\n"
        try? (start + "# Chatterbox: where this Space's work stands, kept on this Mac\n" + line + "\n").write(to: exclude, atomically: true, encoding: .utf8)
    }

    /// Changes whenever the file's text does; nil without a file.
    static func fingerprint(in folder: String) -> String? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: file(in: folder))) else { return nil }
        return SHA256.hash(data: data).prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    static func modified(in folder: String) -> Date? {
        try? FileManager.default.attributesOfItem(atPath: file(in: folder))[.modificationDate] as? Date
    }
}

extension ChatSession {
    /// For a main thread whose STATUS.md something else changed since its last reply: a note with
    /// the next message, once. It never starts a reply by itself.
    /// An Agent hears here of news that never reached a main thread.
    func takeSpaceStatusUpdate() -> String? {
        if let agent = record.agentID { return RuntimeHooks.agentNews(agent) }
        guard record.mainSince != nil, let space = SpaceMain.markedSpace(of: record, hubs: Hubs.currentHubs()),
              let now = SpaceStatus.fingerprint(in: space.folder), now != record.statusSeen else { return nil }
        let first = record.statusSeen == nil
        record.statusSeen = now
        return first ? nil : Prompts.spaceStatusChanged(space.statusFile)
    }

    /// After a main thread's reply: STATUS.md as it left it.
    func noteSpaceStatusSeen() {
        guard record.mainSince != nil, let space = SpaceMain.markedSpace(of: record, hubs: Hubs.currentHubs()) else { return }
        record.statusSeen = SpaceStatus.fingerprint(in: space.folder)
    }
}
