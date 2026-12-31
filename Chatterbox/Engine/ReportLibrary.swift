import CryptoKit
import Foundation

/// The pages agents made (reports, mockups, dashboards), for the phone's Reports page
/// (plans/reports.md). As a turn that wrote or linked one ends, a copy with everything it uses
/// folded in is kept here: the next change becomes another version, and an old one still opens
/// after its files have moved on. The pages themselves are never touched.
@MainActor final class ReportLibrary {
    struct Version: Codable, Equatable {
        var number: Int
        var at: Date
        var bytes: Int
        var hash: String
    }
    struct Report: Codable, Equatable, Identifiable {
        /// The file's own id (ChatSession.mediaID), so the chat and the library mean the same page.
        var id: UUID
        var path: String
        var title: String
        /// The chat that last wrote it.
        var chat: UUID
        var created: Date
        var versions: [Version]
        var pinned: Date?
        /// Taken off the list, its copies deleted (never the page itself); changing the page doesn't bring it back.
        var removed: Bool?
        var updated: Date { versions.last?.at ?? created }
    }
    private struct State: Codable {
        var reports: [Report] = []
        /// Pages from chats before the library existed have been looked for.
        var filled: Bool?
    }

    static let shared = ReportLibrary(root: RuntimePaths.data)
    static let versionsKept = 10
    static let bytesKept = 1_000_000_000

    private let folder: URL
    private var state = State()
    private var byID: [UUID: Int] = [:]
    private(set) var work: Task<Void, Never>?
    /// The list changed: the Mac's window reads it again.
    var onChange: (() -> Void)?

    init(root: URL) {
        folder = root.appendingPathComponent("Reports", isDirectory: true)
        let file = folder.appendingPathComponent("index.json")
        guard let data = try? Data(contentsOf: file) else { return }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        if let saved = try? decoder.decode(State.self, from: data) {
            state = saved
        } else {
            // Set aside, not written over: the pins and versions in it may be recoverable.
            try? FileManager.default.moveItem(at: file, to: folder.appendingPathComponent("index.unreadable-\(Int(Date().timeIntervalSince1970)).json"))
            RuntimeHooks.note("The list of doodles couldn\u{2019}t be read and was set aside")
        }
        reindex()
    }

    private func reindex() { byID = Dictionary(uniqueKeysWithValues: state.reports.enumerated().map { ($1.id, $0) }) }
    private func save() {
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601; encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try encoder.encode(state).write(to: folder.appendingPathComponent("index.json"), options: .atomic)
        } catch { RuntimeHooks.note("The list of doodles couldn\u{2019}t be saved: \(error.localizedDescription)") }
        onChange?()
    }

    // MARK: Reading

    /// Newest first, without the ones taken off the list.
    var reports: [Report] { state.reports.filter { $0.removed != true && !$0.versions.isEmpty }.sorted { $0.updated > $1.updated } }
    func report(_ id: UUID) -> Report? { byID[id].map { state.reports[$0] } }
    func page(_ id: UUID, version: Int? = nil) -> URL? {
        guard let report = report(id), let number = version ?? report.versions.last?.number,
              report.versions.contains(where: { $0.number == number }) else { return nil }
        let url = file(id, number)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }
    private func file(_ id: UUID, _ number: Int) -> URL { folder.appendingPathComponent("\(id.uuidString)/\(number).html") }

    func set(_ id: UUID, pinned: Bool? = nil, removed: Bool? = nil) -> Bool {
        guard let index = byID[id] else { return false }
        if let pinned { state.reports[index].pinned = pinned ? state.reports[index].pinned ?? Date() : nil }
        if let removed {
            state.reports[index].removed = removed ? true : nil
            if removed {
                state.reports[index].pinned = nil
                state.reports[index].versions = []
                try? FileManager.default.removeItem(at: folder.appendingPathComponent(id.uuidString))
            }
        }
        save()
        return true
    }

    private static func real(_ path: String) -> String { URL(fileURLWithPath: path).resolvingSymlinksInPath().path }
    /// The listed report a chat's file is, if it is one.
    func id(of path: String) -> UUID? {
        guard !byID.isEmpty, PagePacker.isPage(URL(fileURLWithPath: path)) else { return nil }
        let id = ChatSession.mediaID(Self.real(path))
        return report(id).flatMap { $0.removed == true || $0.versions.isEmpty ? nil : id }
    }

    // MARK: Keeping

    /// The pages a turn wrote, or its reply links to.
    static func pages(in items: [DisplayItem], folder: String?) -> [String] {
        var paths: [String] = []
        for item in items {
            switch item.kind {
            case .image: paths += (item.attachments ?? []).map(\.path)
            case .assistant where item.phase == .final && item.text.localizedCaseInsensitiveContains(".htm"):
                paths += CompanionDocuments.referenced(in: item.text, folder: folder).map(\.path)
            default: break
            }
        }
        var seen = Set<String>()
        return paths.filter { PagePacker.isPage(URL(fileURLWithPath: $0)) }.map(Self.real).filter { seen.insert($0).inserted }
    }

    func turnEnded(_ session: ChatSession, since started: Date?) {
        guard let started else { return }
        let items = session.record.items.filter { ($0.timestamp ?? .distantPast) >= started }
        let pages = Self.pages(in: items, folder: session.workingFolder)
        if !pages.isEmpty { note(pages.map { ($0, Date()) }, chat: session.id) }
    }

    /// Looks at pages one after another, off the main thread, and keeps those that are new or changed.
    func note(_ pages: [(path: String, at: Date)], chat: UUID) {
        let before = work
        work = Task { @MainActor [weak self] in
            await before?.value
            await self?.look(at: pages, chat: chat)
        }
    }
    private func look(at pages: [(path: String, at: Date)], chat: UUID) async {
        for page in pages {
            // One in the list stays in it, wherever its file is kept later.
            let known = self.report(ChatSession.mediaID(page.path)) != nil
            let packed = await Task.detached(priority: .utility) { () -> (Data, String, String)? in
                let url = URL(fileURLWithPath: page.path)
                guard known || Self.isReport(url), let data = PagePacker.pack(url), !data.isEmpty else { return nil }
                let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                return (data, hash, Self.title(of: data, name: url.lastPathComponent))
            }.value
            if let packed { self.keep(page.path, data: packed.0, hash: packed.1, title: packed.2, chat: chat, at: page.at) }
        }
    }

    private func keep(_ path: String, data: Data, hash: String, title: String, chat: UUID, at: Date) {
        let id = ChatSession.mediaID(path)
        var report = report(id) ?? Report(id: id, path: path, title: title, chat: chat, created: at, versions: [])
        guard report.removed != true, report.versions.last?.hash != hash else { return }
        let number = (report.versions.last?.number ?? 0) + 1
        let url = file(id, number)
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try data.write(to: url, options: .atomic)
        } catch {
            RuntimeHooks.note("\(title) couldn\u{2019}t be kept in Doodles: \(error.localizedDescription)")
            return
        }
        report.title = title; report.chat = chat
        report.versions.append(.init(number: number, at: at, bytes: data.count, hash: hash))
        while report.versions.count > Self.versionsKept { drop(report.versions.removeFirst(), of: id) }
        if let index = byID[id] { state.reports[index] = report } else { state.reports.append(report); reindex() }
        trim()
        save()
    }
    private func drop(_ version: Version, of id: UUID) { try? FileManager.default.removeItem(at: file(id, version.number)) }

    /// Past the limit, the oldest versions go first; each report's newest always stays.
    private func trim() {
        var total = state.reports.reduce(0) { $0 + $1.versions.reduce(0) { $0 + $1.bytes } }
        while total > Self.bytesKept,
              let index = state.reports.indices.filter({ state.reports[$0].versions.count > 1 })
                .min(by: { state.reports[$0].versions[0].at < state.reports[$1].versions[0].at }) {
            let old = state.reports[index].versions.removeFirst()
            drop(old, of: state.reports[index].id)
            total -= old.bytes
        }
    }

    /// Not a website's own source: a file its code repository keeps, or a template.
    nonisolated static func isReport(_ url: URL) -> Bool {
        guard !url.lastPathComponent.lowercased().contains(".template."), !url.pathComponents.contains("node_modules") else { return false }
        var up = url.deletingLastPathComponent()
        while up.path != "/", !FileManager.default.fileExists(atPath: up.appendingPathComponent(".git").path) { up.deleteLastPathComponent() }
        guard up.path != "/" else { return true }
        let git = Process()
        git.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        git.arguments = ["-C", up.path, "ls-files", "--error-unmatch", "--", url.path]
        git.standardOutput = FileHandle.nullDevice; git.standardError = FileHandle.nullDevice; git.standardInput = FileHandle.nullDevice
        guard (try? git.run()) != nil else { return true }
        git.waitUntilExit()
        return git.terminationStatus != 0
    }

    nonisolated static func title(of data: Data, name: String) -> String {
        let head = String(decoding: data.prefix(200_000), as: UTF8.self)
        for pattern in ["<title[^>]*>([\\s\\S]{1,300}?)</title>", "<h1[^>]*>([\\s\\S]{1,300}?)</h1>"] {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
                  let match = regex.firstMatch(in: head, range: NSRange(head.startIndex..., in: head)), let range = Range(match.range(at: 1), in: head) else { continue }
            var text = String(head[range]).replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            for (code, letter) in [("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'"), ("&nbsp;", " "), ("&mdash;", "\u{2014}"), ("&ndash;", "\u{2013}"), ("&middot;", "\u{00B7}"), ("&amp;", "&")] {
                text = text.replacingOccurrences(of: code, with: letter)
            }
            text = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            if !text.isEmpty { return String(text.prefix(140)) }
        }
        return (name as NSString).deletingPathExtension
    }

    // MARK: Pages from before

    /// Once: the pages earlier chats wrote that are still there, as they are now.
    func fill(from conversations: URL) {
        guard state.filled != true else { return }
        let before = work
        work = Task { @MainActor [weak self] in
            await before?.value
            let found = await Task.detached(priority: .utility) { Self.pages(savedIn: conversations) }.value
            guard let self else { return }
            for (chat, pages) in found { await self.look(at: pages, chat: chat) }
            self.state.filled = true
            self.save()
        }
    }
    private struct Saved: Decodable {
        struct Item: Decodable {
            struct File: Decodable { var path: String }
            var kind: String
            var timestamp: Date?
            var attachments: [File]?
        }
        var id: UUID
        var items: [Item]
    }
    nonisolated static func pages(savedIn folder: URL) -> [(UUID, [(path: String, at: Date)])] {
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        var latest: [String: (chat: UUID, at: Date)] = [:]
        for file in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] where file.pathExtension == "json" {
            autoreleasepool {
                guard let data = try? Data(contentsOf: file, options: .mappedIfSafe), data.range(of: Data(".htm".utf8)) != nil,
                      let saved = try? decoder.decode(Saved.self, from: data) else { return }
                for item in saved.items where item.kind == "image" {
                    for page in item.attachments ?? [] {
                        let url = URL(fileURLWithPath: page.path).resolvingSymlinksInPath()
                        guard PagePacker.isPage(url), let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey]),
                              values.isRegularFile == true else { continue }
                        let at = item.timestamp ?? values.contentModificationDate ?? Date()
                        if let other = latest[url.path], other.at >= at { continue }
                        latest[url.path] = (saved.id, at)
                    }
                }
            }
        }
        return Dictionary(grouping: latest.sorted { $0.value.at < $1.value.at }, by: \.value.chat).map { chat, pages in
            (chat, pages.map { ($0.key, $0.value.at) })
        }
    }
}

/// What the Mac windows ask for ("doodles"): this Mac's own over the service's socket, the other
/// Mac's over the link between them. Only ever by a doodle's id, never a path.
extension ReportLibrary {
    /// A page goes in pieces, so no reply is ever large.
    static let piece = 1 << 20

    /// `paths`: where each file is, for this Mac's own window only.
    static func answer(_ body: JSON, model: AppModel, paths: Bool) throws -> JSON {
        func id() throws -> UUID {
            guard let id = body["id"]?.string.flatMap(UUID.init(uuidString:)) else { throw RuntimeFailure("invalid_request") }
            return id
        }
        func list() throws -> JSON {
            var fields = try JSON.value(CompanionMapper.reports(model)).object ?? [:]
            if paths {
                fields["paths"] = .object(Dictionary(uniqueKeysWithValues: shared.reports.map { ($0.id.uuidString, .string($0.path)) }))
            }
            return .object(fields)
        }
        switch body["action"]?.string {
        case "list":
            return try list()
        case "page":
            guard let url = try shared.page(id(), version: body["version"]?.int) else { throw RuntimeFailure("doodle_not_found") }
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            let size = try file.seekToEnd()
            let offset = UInt64(max(0, body["offset"]?.int ?? 0))
            try file.seek(toOffset: min(offset, size))
            let data = try file.read(upToCount: piece) ?? Data()
            return ["data": .string(data.base64EncodedString()), "size": .number(Double(size))]
        case "change":
            guard try shared.set(id(), pinned: body["pinned"]?.bool, removed: body["removed"]?.bool) else { throw RuntimeFailure("doodle_not_found") }
            return try list()
        default: throw RuntimeFailure("invalid_request")
        }
    }
}
