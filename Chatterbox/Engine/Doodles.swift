#if os(macOS) && !CHATTERBOX_HEADLESS
import AppKit
import Observation
import WebKit

/// Doodles in the Mac window (plans/doodles-mac.md): the pages agents made on both Macs, in one
/// list. This Mac's come from its own service (ReportLibrary); the other Mac's over the link
/// between them, with its last list and the pages opened from it kept here for when it's away.
@MainActor @Observable
final class Doodles {
    typealias Ask = @MainActor (JSON) async throws -> JSON

    struct Entry: Identifiable, Equatable {
        let report: Companion.Report
        /// Which Mac it's on: Flavor.localComputer or otherComputer.
        let computer: String
        let isHere: Bool
        var id: String { computer + "/" + report.id.uuidString }
        var place: String { [report.hub, report.space].compactMap { $0 }.joined(separator: " \u{00B7} ") }
    }
    /// The open one; `version` nil follows its newest.
    struct Selection: Equatable { var id: String; var version: Int? }
    enum Away { case offline, outdated }
    enum Problem: LocalizedError {
        case gone(String), interrupted
        var errorDescription: String? {
            switch self {
            case .gone(let computer): "That version is no longer in Doodles on the \(computer)."
            case .interrupted: "The page didn\u{2019}t arrive whole. Try again."
            }
        }
    }

    static let shared = Doodles(data: RuntimePaths.data, other: Flavor.studioConfigured ? Flavor.otherComputer : nil,
                                here: { try await RuntimeClient.shared.request("doodles", body: $0) },
                                there: { try await StudioClient.shared.doodles($0) })

    private(set) var entries: [Entry] = []
    private(set) var loaded = false
    /// Why the other Mac's aren't current; nil while they are.
    private(set) var away: Away?
    /// How much of a page has arrived from the other Mac.
    private(set) var progress: [String: Double] = [:]
    var open: Selection?
    let pictures: DoodlePictures
    /// The other Mac, when there is one.
    let other: String?

    private var here: [Companion.Report] = []
    private var there: [Companion.Report] = []
    private var paths: [String: String] = [:]
    /// When the version last opened here was made, for the dot.
    private var seen: [String: Double]
    private static let seenKey = "macDoodlesSeen"

    @ObservationIgnored private let askHere: Ask
    @ObservationIgnored private let askThere: Ask
    @ObservationIgnored private let library: URL
    @ObservationIgnored private let copies: DoodleCopies
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var fetches: [String: Task<URL, Error>] = [:]
    @ObservationIgnored private var checking = false

    init(data: URL, other: String?, defaults: UserDefaults = AppPreferences.defaults, here: @escaping Ask, there: @escaping Ask) {
        self.other = other
        self.defaults = defaults
        askHere = here
        askThere = there
        library = data.appendingPathComponent("Reports", isDirectory: true)
        copies = DoodleCopies(root: data.appendingPathComponent("OtherMacDoodles", isDirectory: true))
        pictures = DoodlePictures(folder: data.appendingPathComponent("DoodlePictures", isDirectory: true))
        seen = defaults.dictionary(forKey: Self.seenKey) as? [String: Double] ?? [:]
        if other != nil { self.there = copies.list() }
        merge()
        Task.detached(priority: .background) { Self.tidyShared() }
        pictures.page = { [weak self] entry, version in try? await self?.page(entry, version) }
    }

    /// From AppModel.runtimeEvent. As the window starts (or its service is back) both Macs are
    /// asked, so the page is complete, and its pinned ones are here, before it's first opened.
    func runtimeEvent(_ event: RuntimeEvent) {
        if event.kind == "doodles.changed" { Task { await refreshHere() } }
        if event.kind == "runtime.resync" { Task { await refresh() } }
    }

    // MARK: The list

    func refresh() async {
        async let mine: Void = refreshHere()
        async let theirs: Void = refreshThere()
        _ = await (mine, theirs)
    }

    func refreshHere() async {
        // An unreachable service shows its own message in place of every page.
        if let reply = try? await askHere(["action": "list"]) { try? accept(reply, here: true) }
        if !loaded { loaded = true }
    }

    func refreshThere() async {
        guard other != nil, !checking else { return }
        checking = true
        defer { checking = false }
        do {
            try accept(try await askThere(["action": "list"]), here: false)
            if away != nil { away = nil }
        } catch {
            let now = Self.reason(error)
            if away != now { away = now; merge() }
            return
        }
        // Pinned ones are kept ready for when that Mac is asleep.
        for entry in entries where !entry.isHere && entry.report.pinned {
            guard let latest = entry.report.latest, !copies.has(entry.report.id, latest) else { continue }
            _ = try? await page(entry, latest)
        }
    }

    /// It answered but doesn't know the question: an earlier version. Anything else: not reachable.
    static func reason(_ error: Error) -> Away {
        switch error as? StudioLinkError {
        case .remote, .rejected, .incompatible: .outdated
        default: .offline
        }
    }

    private func accept(_ reply: JSON, here isHere: Bool) throws {
        let list = try reply.decode(Companion.Reports.self).reports.filter { !$0.versions.isEmpty }
        if isHere {
            let now = (reply["paths"]?.object ?? [:]).compactMapValues(\.string)
            if now != paths { paths = now }
            guard list != here || !loaded else { return }
            here = list
        } else {
            guard list != there || away != nil else { return }
            there = list
            away = nil
            copies.save(list)
        }
        merge()
        pictures.prune(keeping: Set(list.map(\.id)), computer: isHere ? Flavor.localComputer : other ?? "")
    }

    private func merge() {
        let mine = here.map { Entry(report: $0, computer: Flavor.localComputer, isHere: true) }
        let theirs = away == .outdated ? [] : there.map { Entry(report: $0, computer: other ?? "", isHere: false) }
        let all = (mine + theirs).sorted { $0.report.updated > $1.report.updated }
        if all != entries { entries = all }
    }

    static func matching(_ entries: [Entry], _ query: String) -> [Entry] {
        let words = query.lowercased().split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return entries }
        return entries.filter { entry in
            let text = [entry.report.title, entry.report.name, entry.place, entry.report.chatTitle ?? ""].joined(separator: " ").lowercased()
            return words.allSatisfy { text.contains($0) }
        }
    }

    /// Pinned first; then by place, in the order of each one's newest, or all newest first.
    static func sections(_ entries: [Entry], bySpace: Bool) -> [(title: String, entries: [Entry])] {
        let pinned = entries.filter(\.report.pinned), rest = entries.filter { !$0.report.pinned }
        var result: [(title: String, entries: [Entry])] = pinned.isEmpty ? [] : [("Pinned", pinned)]
        guard bySpace else { return rest.isEmpty ? result : result + [("Newest", rest)] }
        var order: [String] = [], groups: [String: [Entry]] = [:]
        for entry in rest {
            let place = entry.place.isEmpty ? "Other Chats" : entry.place
            if groups[place] == nil { order.append(place) }
            groups[place, default: []].append(entry)
        }
        result += order.map { ($0, groups[$0] ?? []) }
        return result
    }

    // MARK: One of them

    var opened: Entry? { open.flatMap { open in entries.first { $0.id == open.id } } }

    /// Its file, for one on this Mac.
    func path(_ entry: Entry) -> String? { entry.isHere ? paths[entry.report.id.uuidString] : nil }

    /// The doodle a page in a reply is, once it's in the list.
    func entry(at file: URL) -> Entry? {
        guard !paths.isEmpty else { return nil }
        let path = file.resolvingSymlinksInPath().path
        guard let id = paths.first(where: { $0.value == path })?.key else { return nil }
        return entries.first { $0.isHere && $0.report.id.uuidString == id }
    }

    /// Changed since it was last opened here; one never opened counts for its first week.
    func isNew(_ entry: Entry) -> Bool {
        guard let latest = entry.report.latest else { return false }
        if let seen = seen[entry.id] { return latest.at.timeIntervalSinceReferenceDate > seen + 0.5 }
        return latest.at > Date().addingTimeInterval(-7 * 86400)
    }

    func sawVersion(_ version: Companion.Report.Version, of entry: Entry) {
        let at = version.at.timeIntervalSinceReferenceDate
        guard at > seen[entry.id] ?? 0 else { return }
        seen[entry.id] = at
        defaults.set(seen, forKey: Self.seenKey)
    }

    func change(_ entry: Entry, pinned: Bool? = nil, removed: Bool? = nil) async throws {
        var body: [String: JSON] = ["action": "change", "id": .string(entry.report.id.uuidString)]
        if let pinned { body["pinned"] = .bool(pinned) }
        if let removed { body["removed"] = .bool(removed) }
        try accept(try await (entry.isHere ? askHere : askThere)(.object(body)), here: entry.isHere)
        if removed == true, open?.id == entry.id { open = nil }
    }

    // MARK: Its page

    static func key(_ entry: Entry, _ version: Companion.Report.Version) -> String { entry.id + "/\(version.number)" }

    /// The kept page as a file here: this Mac's library's own, or a copy of the other Mac's.
    func page(_ entry: Entry, _ version: Companion.Report.Version) async throws -> URL {
        let id = entry.report.id
        if entry.isHere {
            let file = library.appendingPathComponent("\(id.uuidString)/\(version.number).html")
            guard FileManager.default.fileExists(atPath: file.path) else { throw Problem.gone(entry.computer) }
            return file
        }
        if let file = copies.open(id, version) { return file }
        let key = Self.key(entry, version)
        if let running = fetches[key] { return try await running.value }
        let task = Task { try await fetch(entry, version, key: key) }
        fetches[key] = task
        defer { fetches[key] = nil; progress[key] = nil }
        return try await task.value
    }

    /// The newest of its versions already here, for when its Mac is away.
    func newestCopy(_ entry: Entry) -> Companion.Report.Version? {
        entry.isHere ? nil : entry.report.versions.last { copies.has(entry.report.id, $0) }
    }

    private func fetch(_ entry: Entry, _ version: Companion.Report.Version, key: String) async throws -> URL {
        var data = Data()
        while true {
            let reply: JSON
            do {
                reply = try await askThere(["action": "page", "id": .string(entry.report.id.uuidString),
                                            "version": .number(Double(version.number)), "offset": .number(Double(data.count))])
            } catch StudioLinkError.remote { throw Problem.gone(entry.computer) }
            guard let piece = reply["data"]?.string.flatMap({ Data(base64Encoded: $0) }), let size = reply["size"]?.int else { throw Problem.interrupted }
            data.append(piece)
            if size > 0 { progress[key] = min(1, Double(data.count) / Double(size)) }
            if data.count >= size { break }
            guard !piece.isEmpty else { throw Problem.interrupted }
        }
        guard data.count == version.bytes else { throw Problem.interrupted }
        let whole = data, copies = copies, id = entry.report.id
        guard let file = await Task.detached(priority: .userInitiated, operation: { copies.save(whole, for: id, version) }).value else { throw Problem.interrupted }
        return file
    }

    /// A copy named after the doodle, to share, publish or open in a browser.
    nonisolated static func named(_ file: URL, _ entry: Entry, _ version: Companion.Report.Version) -> URL? {
        let title = entry.report.title.components(separatedBy: CharacterSet(charactersIn: "/:\\\n")).joined(separator: "-")
        let folder = sharing.appendingPathComponent("\(entry.report.id.uuidString)-\(version.number)-\(Int(version.at.timeIntervalSince1970))", isDirectory: true)
        let url = folder.appendingPathComponent(String(title.prefix(80)).trimmingCharacters(in: CharacterSet(charactersIn: ". ")) + ".html")
        if FileManager.default.fileExists(atPath: url.path) { return url }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            // Put in place whole, so two asking at once both get it.
            let new = folder.appendingPathComponent(UUID().uuidString)
            try FileManager.default.copyItem(at: file, to: new)
            if (try? FileManager.default.moveItem(at: new, to: url)) == nil { try? FileManager.default.removeItem(at: new) }
        } catch {}
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }
    nonisolated private static var sharing: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("Doodles-\(Flavor.current.rawValue)", isDirectory: true)
    }
    /// The files made to share or open elsewhere go after a week.
    nonisolated private static func tidyShared() {
        let fm = FileManager.default
        for folder in (try? fm.contentsOfDirectory(at: sharing, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
            guard let at = try? folder.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, at < Date().addingTimeInterval(-7 * 86400) else { continue }
            try? fm.removeItem(at: folder)
        }
    }
}

/// The other Mac's list and the pages opened from it. A version's file carries its date: a list
/// that starts over there can't bring back an earlier page under the same number.
struct DoodleCopies: Sendable {
    let root: URL
    var limit = 300 << 20

    private var listURL: URL { root.appendingPathComponent("list.json") }
    private func file(_ id: UUID, _ version: Companion.Report.Version) -> URL {
        root.appendingPathComponent("\(id.uuidString)/\(version.number)-\(Int(version.at.timeIntervalSince1970)).html")
    }

    func list() -> [Companion.Report] {
        guard let data = try? Data(contentsOf: listURL) else { return [] }
        return (try? Companion.decoder.decode([Companion.Report].self, from: data)) ?? []
    }

    /// Saves the list, and lets go of copies of what's no longer in it.
    func save(_ list: [Companion.Report]) {
        if let data = try? Companion.encoder.encode(list) { write(data, to: listURL) }
        let fm = FileManager.default
        let kept = Dictionary(list.map { report in (report.id.uuidString, Set(report.versions.map { file(report.id, $0).lastPathComponent })) }, uniquingKeysWith: { first, _ in first })
        for name in (try? fm.contentsOfDirectory(atPath: root.path)) ?? [] where UUID(uuidString: name) != nil {
            let folder = root.appendingPathComponent(name)
            guard let versions = kept[name] else { try? fm.removeItem(at: folder); continue }
            for page in (try? fm.contentsOfDirectory(atPath: folder.path)) ?? [] where !versions.contains(page) {
                try? fm.removeItem(at: folder.appendingPathComponent(page))
            }
        }
    }

    func has(_ id: UUID, _ version: Companion.Report.Version) -> Bool { FileManager.default.fileExists(atPath: file(id, version).path) }

    /// Marks it as opened now: the ones opened longest ago go first when space runs out.
    func open(_ id: UUID, _ version: Companion.Report.Version) -> URL? {
        let url = file(id, version)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        return url
    }

    func save(_ data: Data, for id: UUID, _ version: Companion.Report.Version) -> URL? {
        let url = file(id, version)
        guard write(data, to: url) else { return nil }
        trim(keeping: url)
        return url
    }

    @discardableResult private func write(_ data: Data, to url: URL) -> Bool {
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try data.write(to: url, options: .atomic)
            return true
        } catch { return false }
    }

    private func trim(keeping new: URL) {
        let fm = FileManager.default, pinned = Set(list().filter(\.pinned).map(\.id.uuidString))
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey]
        var pages: [(url: URL, size: Int, at: Date)] = []
        for folder in (try? fm.contentsOfDirectory(atPath: root.path)) ?? [] where UUID(uuidString: folder) != nil {
            let inside = (try? fm.contentsOfDirectory(at: root.appendingPathComponent(folder), includingPropertiesForKeys: Array(keys))) ?? []
            for url in inside {
                guard let values = try? url.resourceValues(forKeys: keys) else { continue }
                pages.append((url, values.fileSize ?? 0, values.contentModificationDate ?? .distantPast))
            }
        }
        var total = pages.reduce(0) { $0 + $1.size }
        for page in pages.sorted(by: { $0.at < $1.at }) where total > limit {
            let folder = page.url.deletingLastPathComponent().lastPathComponent
            guard !pinned.contains(folder), !(folder == new.deletingLastPathComponent().lastPathComponent && page.url.lastPathComponent == new.lastPathComponent) else { continue }
            try? fm.removeItem(at: page.url)
            total -= page.size
        }
    }
}

// MARK: - Pictures

/// The cards' pictures: the top of each page, drawn once per version and kept as a small file.
/// One at a time, only for cards on screen, and not while the Mac is busy.
@MainActor @Observable
final class DoodlePictures {
    private(set) var images: [String: NSImage] = [:]
    @ObservationIgnored var page: (Doodles.Entry, Companion.Report.Version) async -> URL? = { _, _ in nil }
    @ObservationIgnored var calm: () -> Bool = { MacPressureModel.shared.pressure?.isOK ?? true }
    @ObservationIgnored private let folder: URL
    @ObservationIgnored private var visible: Set<String> = []
    @ObservationIgnored private var queue: [Doodles.Entry] = []
    @ObservationIgnored private var failed: Set<String> = []
    @ObservationIgnored private var drawing: Task<Void, Never>?
    /// Larger pages aren't fetched or drawn just for a picture.
    static let largest = 5 << 20
    private static let kept = 150

    init(folder: URL) { self.folder = folder }

    static func name(_ entry: Doodles.Entry) -> String {
        let latest = entry.report.latest
        return "\(entry.computer)_\(entry.report.id.uuidString)_\(latest?.number ?? 0)-\(Int(latest?.at.timeIntervalSince1970 ?? 0))"
    }
    func image(_ entry: Doodles.Entry) -> NSImage? { images[Self.name(entry)] }

    func appeared(_ entry: Doodles.Entry) {
        let name = Self.name(entry), url = folder.appendingPathComponent(name + ".jpg")
        visible.insert(name)
        guard images[name] == nil, !failed.contains(name) else { return }
        Task {
            if let data = await Task.detached(operation: { try? Data(contentsOf: url) }).value, let image = NSImage(data: data) {
                keep(image, name)
                return
            }
            guard visible.contains(name), images[name] == nil, !queue.contains(where: { Self.name($0) == name }) else { return }
            queue.append(entry)
            drawNext()
        }
    }

    func disappeared(_ entry: Doodles.Entry) {
        let name = Self.name(entry)
        visible.remove(name)
        queue.removeAll { Self.name($0) == name }
    }

    private func keep(_ image: NSImage, _ name: String) {
        if images.count >= Self.kept { images = images.filter { visible.contains($0.key) } }
        images[name] = image
    }

    private func drawNext() {
        guard drawing == nil else { return }
        drawing = Task {
            while let entry = queue.first {
                guard calm() else { try? await Task.sleep(for: .seconds(5)); continue }
                queue.removeFirst()
                let name = Self.name(entry)
                guard let latest = entry.report.latest, latest.bytes <= Self.largest else { failed.insert(name); continue }
                // Its Mac may be away: asked for again when the card next appears.
                guard let file = await page(entry, latest) else { continue }
                guard let image = await DoodleDrawer.draw(file) else { failed.insert(name); continue }
                keep(image, name)
                save(image, name, prefix: "\(entry.computer)_\(entry.report.id.uuidString)_")
            }
            drawing = nil
        }
    }

    private func save(_ image: NSImage, _ name: String, prefix: String) {
        guard let tiff = image.tiffRepresentation else { return }
        let folder = folder
        Task.detached(priority: .utility) {
            guard let jpeg = NSBitmapImageRep(data: tiff)?.representation(using: .jpeg, properties: [.compressionFactor: 0.75]) else { return }
            let fm = FileManager.default
            try? fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            for old in (try? fm.contentsOfDirectory(atPath: folder.path)) ?? [] where old.hasPrefix(prefix) { try? fm.removeItem(at: folder.appendingPathComponent(old)) }
            try? jpeg.write(to: folder.appendingPathComponent(name + ".jpg"), options: .atomic)
        }
    }

    /// Lets go of the pictures of doodles that are no longer in a Mac's list.
    func prune(keeping ids: Set<UUID>, computer: String) {
        let folder = folder
        Task.detached(priority: .background) {
            for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] {
                let parts = name.split(separator: "_")
                guard parts.count == 3, parts[0] == computer, let id = UUID(uuidString: String(parts[1])), !ids.contains(id) else { continue }
                try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
            }
        }
    }
}

/// Draws the top of a page in a window that's never shown: the plan's check found it quicker and
/// lighter on the main thread than a page with no window at all.
@MainActor
final class DoodleDrawer: NSObject, WKNavigationDelegate {
    static let size = NSSize(width: 1000, height: 660)
    private var loaded: CheckedContinuation<Bool, Never>?

    static func draw(_ file: URL) async -> NSImage? { await DoodleDrawer().draw(file) }

    private func draw(_ file: URL) async -> NSImage? {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        // A game's music doesn't start for its picture.
        config.mediaTypesRequiringUserActionForPlayback = .all
        let view = WKWebView(frame: NSRect(origin: .zero, size: Self.size), configuration: config)
        view.navigationDelegate = self
        let window = NSWindow(contentRect: view.frame, styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.isExcludedFromWindowsMenu = true
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = view
        defer {
            view.stopLoading()
            view.navigationDelegate = nil
            window.contentView = nil
            window.close()
        }
        view.loadFileURL(file, allowingReadAccessTo: file)
        let limit = Task { try? await Task.sleep(for: .seconds(5)); finish(false) }
        let ok = await withCheckedContinuation { loaded = $0 }
        limit.cancel()
        guard ok else { return nil }
        // Charts and layouts drawn by the page's own script.
        try? await Task.sleep(for: .milliseconds(400))
        let snapshot = WKSnapshotConfiguration()
        snapshot.snapshotWidth = 480
        return try? await view.takeSnapshot(configuration: snapshot)
    }

    private func finish(_ ok: Bool) { loaded?.resume(returning: ok); loaded = nil }
    func webView(_ view: WKWebView, didFinish navigation: WKNavigation!) { finish(true) }
    func webView(_ view: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { finish(false) }
    func webView(_ view: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { finish(false) }
    func webViewWebContentProcessDidTerminate(_ view: WKWebView) { finish(false) }
    func webView(_ view: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        decisionHandler(action.targetFrame?.isMainFrame == false || action.request.url?.isFileURL == true ? .allow : .cancel)
    }
}
#endif
