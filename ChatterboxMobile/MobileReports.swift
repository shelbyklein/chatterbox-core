import SwiftUI
import UIKit
import WebKit

// Doodles on the phone, called reports in the code (plans/reports.md): pages agents made, listed by Space, opened full
// screen, and kept on the device once opened. The Mac keeps the pages and their versions
// (ReportLibrary) and sends each one packed, with its pictures inside.

/// The copies on this device, one folder per paired Mac.
struct MobileReportCache: Sendable {
    let hostID: UUID?
    static let limit = 300 << 20

    static var root: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Reports", isDirectory: true)
    }
    private var folder: URL { Self.root.appendingPathComponent(hostID?.uuidString ?? "primary", isDirectory: true) }
    private var listURL: URL { folder.appendingPathComponent("list.json") }
    private func pageURL(_ id: UUID, _ version: Int) -> URL { folder.appendingPathComponent("\(id.uuidString)/\(version).html") }
    private func pictureURL(_ id: UUID) -> URL { folder.appendingPathComponent("\(id.uuidString)/picture.jpg") }

    func list() -> [Companion.Report] {
        guard let data = try? Data(contentsOf: listURL) else { return [] }
        return (try? Companion.decoder.decode([Companion.Report].self, from: data)) ?? []
    }

    /// Saves the list, and lets go of copies of reports that are no longer in it.
    func save(_ reports: [Companion.Report]) {
        let fm = FileManager.default
        // A Mac whose list started over counts from version 1 again: a copy of another version 1 goes.
        let before = Dictionary(list().map { ($0.id, $0.versions) }, uniquingKeysWith: { first, _ in first })
        for report in reports {
            for old in before[report.id] ?? [] {
                if let now = report.versions.first(where: { $0.number == old.number }), abs(now.at.timeIntervalSince(old.at)) < 2 { continue }
                try? fm.removeItem(at: pageURL(report.id, old.number))
            }
        }
        write((try? Companion.encoder.encode(reports)) ?? Data("[]".utf8), to: listURL)
        let kept = Set(reports.map(\.id.uuidString))
        for name in (try? fm.contentsOfDirectory(atPath: folder.path)) ?? [] where UUID(uuidString: name) != nil && !kept.contains(name) {
            try? fm.removeItem(at: folder.appendingPathComponent(name))
        }
    }

    func has(_ id: UUID, version: Int) -> Bool { FileManager.default.fileExists(atPath: pageURL(id, version).path) }

    func page(_ id: UUID, version: Int) -> Data? {
        let url = pageURL(id, version)
        guard let data = try? Data(contentsOf: url) else { return nil }
        // The date is when it was last opened: the oldest go first when space runs out.
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        return data
    }

    func save(_ data: Data, for id: UUID, version: Int) {
        write(data, to: pageURL(id, version))
        trim()
    }

    /// The newest version saved here, for when the Mac can't be asked.
    func newest(_ id: UUID) -> Int? {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent(id.uuidString).path)) ?? []
        return names.filter { $0.hasSuffix(".html") }.compactMap { Int($0.dropLast(5)) }.max()
    }

    func picture(_ id: UUID) -> UIImage? { UIImage(contentsOfFile: pictureURL(id).path) }
    func savePicture(_ image: UIImage, for id: UUID) {
        if let data = image.jpegData(compressionQuality: 0.7) { write(data, to: pictureURL(id)) }
    }

    func clear() { try? FileManager.default.removeItem(at: folder) }

    private func write(_ data: Data, to url: URL) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var root = Self.root, values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? root.setResourceValues(values)
        try? data.write(to: url, options: .atomic)
    }

    /// Past the limit, the pages opened longest ago go; pinned reports stay.
    private func trim() {
        let fm = FileManager.default, pinned = Set(list().filter(\.pinned).map(\.id.uuidString))
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey]
        guard let files = fm.enumerator(at: Self.root, includingPropertiesForKeys: Array(keys)) else { return }
        var pages: [(url: URL, size: Int, at: Date)] = []
        for case let url as URL in files where url.pathExtension == "html" {
            guard let values = try? url.resourceValues(forKeys: keys) else { continue }
            pages.append((url, values.fileSize ?? 0, values.contentModificationDate ?? .distantPast))
        }
        var total = pages.reduce(0) { $0 + $1.size }
        for page in pages.sorted(by: { $0.at < $1.at }).dropLast() where total > Self.limit {
            guard !pinned.contains(page.url.deletingLastPathComponent().lastPathComponent) else { continue }
            try? fm.removeItem(at: page.url)
            total -= page.size
        }
    }
}

/// Which version of each report was last opened here, for the "new" dot.
@MainActor enum MobileReportsSeen {
    private static let key = "mobileReportsSeen"
    static func version(_ id: UUID) -> Int? { (AppPreferences.defaults.dictionary(forKey: key) as? [String: Int])?[id.uuidString] }
    static func opened(_ id: UUID, version: Int) {
        var all = (AppPreferences.defaults.dictionary(forKey: key) as? [String: Int]) ?? [:]
        guard version > all[id.uuidString] ?? 0 else { return }
        all[id.uuidString] = version
        AppPreferences.defaults.set(all, forKey: key)
    }
    /// Changed since it was last opened; one never opened counts for its first week.
    static func isNew(_ report: Companion.Report) -> Bool {
        guard let latest = report.latest else { return false }
        if let seen = version(report.id) { return latest.number > seen }
        return latest.at > Date().addingTimeInterval(-7 * 86400)
    }
}

/// The session to open once Reports has closed.
struct MobileReportPick: Equatable {
    let chat: UUID
    let ownerKey: String
}

// MARK: - The Reports page

struct MobileReportsView: View {
    let openChat: (MobileReportPick) -> Void
    @Environment(MobileStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @AppStorage("mobileReportsBySpace") private var bySpace = true
    @State private var lists: [String: [Companion.Report]] = [:]
    /// Which reports' newest versions are on this device.
    @State private var saved: Set<UUID> = []
    @State private var pictures: [UUID: UIImage] = [:]
    @State private var unreachable: [String] = []
    @State private var loaded = false
    @State private var query = ""
    @State private var viewing: Entry?
    @State private var removing: Entry?
    @State private var problem: String?

    struct Entry: Identifiable {
        let report: Companion.Report
        let owner: MobileStore
        var id: String { owner.computerKey + report.id.uuidString }
        @MainActor var place: String { [report.hub, report.space].compactMap { $0 }.joined(separator: " · ") }
    }

    private var macs: [MobileStore] {
        if let hosts = store.hosts, !hosts.paired.isEmpty { return hosts.paired }
        return [store]
    }

    private var entries: [Entry] {
        let words = query.lowercased().split(separator: " ")
        return macs.flatMap { mac in (lists[mac.computerKey] ?? []).map { Entry(report: $0, owner: mac) } }
            .filter { entry in
                let text = [entry.report.title, entry.report.name, entry.place, entry.report.chatTitle ?? ""].joined(separator: " ").lowercased()
                return words.allSatisfy { text.contains($0) }
            }
            .sorted { $0.report.updated > $1.report.updated }
    }

    private var sections: [(title: String, entries: [Entry])] {
        let all = entries, pinned = all.filter(\.report.pinned), rest = all.filter { !$0.report.pinned }
        var result: [(title: String, entries: [Entry])] = pinned.isEmpty ? [] : [("Pinned", pinned)]
        if bySpace {
            // In the order of each place's newest report.
            var order: [String] = [], groups: [String: [Entry]] = [:]
            for entry in rest {
                let place = entry.place.isEmpty ? "Other chats" : entry.place
                if groups[place] == nil { order.append(place) }
                groups[place, default: []].append(entry)
            }
            result += order.map { ($0, groups[$0] ?? []) }
        } else if !rest.isEmpty {
            result.append((pinned.isEmpty ? "" : "Newest", rest))
        }
        return result
    }

    var body: some View {
        NavigationStack {
            List {
                if !unreachable.isEmpty {
                    Label("Can't reach \(unreachable.joined(separator: " and ")) right now. Doodles you've opened still work.", systemImage: "wifi.slash")
                        .font(.footnote).foregroundStyle(.secondary)
                        .accessibilityIdentifier("reports-offline")
                }
                ForEach(sections, id: \.title) { section in
                    Section(section.title) {
                        ForEach(section.entries) { row($0) }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .overlay { if entries.isEmpty { empty } }
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search doodles")
            .navigationTitle("Doodles")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Picker("Order", selection: $bySpace) {
                            Label("By Space", systemImage: "square.stack").tag(true)
                            Label("Newest First", systemImage: "clock").tag(false)
                        }
                    } label: { Image(systemName: "arrow.up.arrow.down") }
                        .accessibilityLabel("Order")
                        .accessibilityIdentifier("reports-order")
                }
            }
            .refreshable { await refresh() }
            .task { await refresh() }
            .fullScreenCover(item: $viewing, onDismiss: look) { entry in
                MobileReportViewer(id: entry.report.id, title: entry.report.title, openChat: { chat in
                    openChat(MobileReportPick(chat: chat, ownerKey: entry.owner.computerKey))
                    dismiss()
                }, changed: { lists[entry.owner.computerKey] = $0 })
                .environment(entry.owner)
            }
            .confirmationDialog("Remove “\(removing?.report.title ?? "")” from Doodles?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                                titleVisibility: .visible, presenting: removing) { entry in
                Button("Remove from Doodles", role: .destructive) { change(entry, .init(removed: true)) }
            } message: { _ in Text("Its saved versions go too. The file itself stays on your Mac.") }
            .alert("Couldn't change the doodle", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(problem ?? "") }
        }
    }

    @ViewBuilder private var empty: some View {
        if !query.isEmpty {
            ContentUnavailableView.search(text: query)
        } else if !loaded {
            ProgressView()
        } else {
            ContentUnavailableView("No Doodles Yet", systemImage: "scribble.variable",
                                   description: Text("When an agent makes a page for you, like a report, a mockup or a little game, it shows up here."))
        }
    }

    private func row(_ entry: Entry) -> some View {
        let report = entry.report
        return Button { viewing = entry } label: {
            HStack(spacing: 12) {
                Group {
                    if let picture = pictures[report.id] {
                        Image(uiImage: picture).resizable().aspectRatio(contentMode: .fill)
                    } else {
                        Image(systemName: "scribble.variable").font(.title3).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(Color(uiColor: .tertiarySystemFill))
                    }
                }
                .frame(width: 60, height: 60, alignment: .top)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.1)))
                .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(report.title).lineLimit(2)
                    HStack(spacing: 4) {
                        if macs.count > 1 { ComputerIcon(entry.owner.defaultComputerLabel, displayName: entry.owner.computerLabel) }
                        Text(detail(entry)).lineLimit(2)
                    }
                    .font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                if saved.contains(report.id) {
                    Image(systemName: "arrow.down.circle").font(.caption).foregroundStyle(.secondary)
                        .accessibilityLabel("Saved on this device")
                }
                if MobileReportsSeen.isNew(report) {
                    Circle().fill(Color.accentColor).frame(width: 9, height: 9).accessibilityLabel("New")
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("report-row")
        .swipeActions(edge: .leading) { pinButton(entry).tint(.orange) }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button { removing = entry } label: { Label("Remove", systemImage: "trash") }.tint(.red)
        }
        .contextMenu {
            pinButton(entry)
            if let chat = report.chat {
                Button { openChat(MobileReportPick(chat: chat, ownerKey: entry.owner.computerKey)); dismiss() } label: {
                    Label("Open Chat", systemImage: "text.bubble")
                }
            }
            Button(role: .destructive) { removing = entry } label: { Label("Remove from Doodles", systemImage: "trash") }
        }
    }

    private func pinButton(_ entry: Entry) -> some View {
        Button { change(entry, .init(pinned: !entry.report.pinned)) } label: {
            Label(entry.report.pinned ? "Unpin" : "Pin", systemImage: entry.report.pinned ? "pin.slash" : "pin")
        }
    }

    private func detail(_ entry: Entry) -> String {
        let report = entry.report
        return [MobileNewReplies.shortRelativeFormatter.localizedString(for: min(report.updated, Date()), relativeTo: Date()),
                report.versions.count > 1 ? "Version \(report.latest?.number ?? 1)" : nil,
                report.pinned && !entry.place.isEmpty ? entry.place : report.chatTitle].compactMap { $0 }.joined(separator: " · ")
    }

    private func change(_ entry: Entry, _ change: Companion.ReportChange) {
        Task {
            do { lists[entry.owner.computerKey] = try await entry.owner.changeReport(entry.report.id, change); look() }
            catch { problem = error.localizedDescription }
        }
    }

    /// What's saved here first, then what each Mac has now, all asked at once.
    private func refresh() async {
        for mac in macs where lists[mac.computerKey] == nil {
            let known = MobileReportCache(hostID: mac.hostID).list()
            if !known.isEmpty { lists[mac.computerKey] = known }
        }
        look()
        var missing: [String] = []
        await withTaskGroup(of: (MobileStore, [Companion.Report]?).self) { group in
            for mac in macs { group.addTask { (mac, try? await mac.reports()) } }
            for await (mac, reports) in group {
                if let reports { lists[mac.computerKey] = reports } else { missing.append(mac.computerLabel) }
            }
        }
        guard !Task.isCancelled else { return }
        unreachable = missing.sorted()
        loaded = true
        look()
        // Pinned ones are kept ready for when the Mac is asleep.
        for mac in macs {
            for report in lists[mac.computerKey] ?? [] where report.pinned {
                guard !Task.isCancelled, let latest = report.latest, !saved.contains(report.id) else { continue }
                _ = try? await mac.reportPage(report.id, version: latest.number)
            }
        }
        look()
    }

    private func look() {
        var here: Set<UUID> = []
        for mac in macs {
            let cache = MobileReportCache(hostID: mac.hostID)
            for report in lists[mac.computerKey] ?? [] {
                if let latest = report.latest, cache.has(report.id, version: latest.number) { here.insert(report.id) }
                if let picture = cache.picture(report.id) { pictures[report.id] = picture }
            }
        }
        saved = here
    }
}

// MARK: - One report, full screen

struct MobileReportViewer: View {
    let id: UUID
    let title: String
    /// Only from the Reports page; in a chat, the chat is right behind it.
    var openChat: ((UUID) -> Void)?
    var changed: ([Companion.Report]) -> Void = { _ in }
    @Environment(MobileStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var report: Companion.Report?
    /// The version picked in the menu; nil follows the newest.
    @State private var picked: Int?
    @State private var shown: (version: Int, html: String)?
    @State private var progress: Double?
    @State private var problem: String?
    @State private var note: String?
    @State private var attempt = 0
    @State private var shared: SharedReport?

    private struct SharedReport: Identifiable { let url: URL; var id: URL { url } }
    private struct Request: Hashable { let picked: Int?; let attempt: Int }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if let note {
                    Text(note).font(.caption).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity).padding(.vertical, 6).padding(.horizontal)
                        .accessibilityIdentifier("report-note")
                }
                if let shown {
                    ReportPage(html: shown.html) { image in
                        if shown.version == report?.latest?.number { MobileReportCache(hostID: store.hostID).savePicture(image, for: id) }
                    }
                    .ignoresSafeArea(edges: .bottom)
                    .accessibilityIdentifier("report-page")
                } else if let problem {
                    VStack(spacing: 16) {
                        Text(problem).multilineTextAlignment(.center)
                        Button("Try Again") { self.problem = nil; attempt += 1 }
                    }.padding().frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    VStack(spacing: 12) {
                        ProgressView(value: progress)
                        Text("Getting the doodle from your Mac…").foregroundStyle(.secondary)
                    }.padding().frame(maxWidth: 360, maxHeight: .infinity)
                }
            }
            .navigationTitle(report?.title ?? title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { share() } label: { Label("Share", systemImage: "square.and.arrow.up") }
                        .disabled(shown == nil).accessibilityIdentifier("report-share")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu { menu } label: { Label("More", systemImage: "ellipsis.circle") }
                        .disabled(report == nil).accessibilityIdentifier("report-menu")
                }
            }
            .task(id: Request(picked: picked, attempt: attempt)) { await load() }
            .sheet(item: $shared) { FileShareSheet(url: $0.url) }
        }
    }

    @ViewBuilder private var menu: some View {
        if let report {
            Button { pin(!report.pinned) } label: {
                Label(report.pinned ? "Unpin" : "Pin", systemImage: report.pinned ? "pin.slash" : "pin")
            }
            if let openChat, let chat = report.chat {
                Button { openChat(chat) } label: { Label("Open Chat", systemImage: "text.bubble") }
            }
            Section("Versions") {
                Picker("Versions", selection: Binding(get: { shown?.version ?? 0 }, set: { picked = $0 == report.latest?.number ? nil : $0 })) {
                    ForEach(report.versions.reversed()) { version in
                        Text("Version \(version.number) · " + version.at.formatted(date: .abbreviated, time: .shortened)).tag(version.number)
                    }
                }
            }
        }
    }

    /// The copy here right away, then the newest version when the Mac has one.
    private func load() async {
        problem = nil
        let cache = MobileReportCache(hostID: store.hostID)
        if report == nil { report = cache.list().first { $0.id == id } }
        if let picked { await show(picked); return }
        if let known = report?.latest?.number, shown?.version != known, cache.has(id, version: known) { await show(known) }
        do {
            let all = try await store.reports()
            changed(all)
            guard let now = all.first(where: { $0.id == id }) else {
                if shown == nil { problem = "This one is no longer in Doodles. Its file may still be on your Mac." }
                return
            }
            report = now
            note = nil
            if let latest = now.latest, shown?.version != latest.number { await show(latest.number) }
        } catch {
            guard !Task.isCancelled else { return }
            if shown == nil, let newest = cache.newest(id) { await show(newest) }
            if let shown {
                let at = report?.versions.first { $0.number == shown.version }?.at
                note = "Can't reach your Mac. This is the copy saved here" + (at.map { " from " + $0.formatted(date: .abbreviated, time: .shortened) } ?? "") + "."
            } else { problem = error.localizedDescription }
        }
    }

    private func show(_ version: Int) async {
        progress = nil
        do {
            let data = try await store.reportPage(id, version: version) { received, expected in
                progress = expected > 0 ? Double(received) / Double(expected) : nil
            }
            guard !Task.isCancelled else { return }
            let html = await Task.detached { PreviewWebView.fittingPhone(String(decoding: data, as: UTF8.self)) }.value
            shown = (version, html)
            let latest = report?.latest?.number
            note = latest.map { version < $0 } == true ? "An earlier version. The newest is version \(latest ?? 0)." : nil
            MobileReportsSeen.opened(id, version: version)
        } catch {
            guard !Task.isCancelled else { return }
            if shown == nil { problem = error.localizedDescription }
            else { note = "Couldn't get version \(version): \(error.localizedDescription)"; picked = nil }
        }
    }

    private func pin(_ pinned: Bool) {
        Task {
            do {
                let all = try await store.changeReport(id, .init(pinned: pinned))
                changed(all)
                report = all.first { $0.id == id } ?? report
            } catch { note = "Couldn't \(pinned ? "pin" : "unpin") it: \(error.localizedDescription)" }
        }
    }

    /// One file, pictures included, named after the report.
    private func share() {
        guard let shown else { return }
        let name = (report?.title ?? title).components(separatedBy: CharacterSet(charactersIn: "/:\\\n")).joined(separator: "-")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("SharedReport", isDirectory: true)
        try? FileManager.default.removeItem(at: folder)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let url = folder.appendingPathComponent(String(name.prefix(80)) + ".html")
            try Data(shown.html.utf8).write(to: url)
            shared = SharedReport(url: url)
        } catch { note = "Couldn't prepare the file to share." }
    }
}

/// The page itself: scrolls, zooms, keeps nothing between openings, and opens web links in Safari.
private struct ReportPage: UIViewRepresentable {
    let html: String
    let picture: (UIImage) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.ignoresViewportScaleLimits = true
        config.allowsInlineMediaPlayback = true
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator
        context.coordinator.picture = picture
        context.coordinator.load(html, in: view)
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {
        context.coordinator.picture = picture
        if context.coordinator.html != html { context.coordinator.load(html, in: view) }
    }

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate {
        var html = ""
        var picture: (UIImage) -> Void = { _ in }

        func load(_ page: String, in view: WKWebView) {
            html = page
            view.loadHTMLString(page, baseURL: nil)
        }

        func webView(_ view: WKWebView, didFinish navigation: WKNavigation!) {
            let page = html
            Task { [weak self, weak view] in
                try? await Task.sleep(for: .milliseconds(700))
                guard let self, let view, self.html == page, view.window != nil,
                      view.scrollView.contentOffset.y <= 0 else { return }
                let config = WKSnapshotConfiguration()
                config.snapshotWidth = 240
                if let image = try? await view.takeSnapshot(configuration: config), self.html == page { self.picture(image) }
            }
        }

        func webViewWebContentProcessDidTerminate(_ view: WKWebView) { load(html, in: view) }

        /// Links inside the page (a table of contents) move it; anything else leaves it alone and
        /// opens in Safari when it was tapped.
        func webView(_ view: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
            let url = action.request.url, scheme = url?.scheme?.lowercased() ?? "about"
            if let frame = action.targetFrame, !frame.isMainFrame || scheme == "about" { return decisionHandler(.allow) }
            if action.navigationType == .linkActivated, let url, ["http", "https", "mailto", "tel"].contains(scheme) {
                UIApplication.shared.open(url)
            }
            decisionHandler(.cancel)
        }
    }
}

// MARK: - In a chat

/// A page an agent made, in its reply: the top of it, and a tap for all of it.
struct MobileReportCard: View {
    let file: Companion.File
    let chat: UUID
    @State private var opening = false

    static func shows(_ file: Companion.File) -> Bool {
        ["html", "htm"].contains((file.name as NSString).pathExtension.lowercased())
    }

    var body: some View {
        Button { opening = true } label: {
            VStack(alignment: .leading, spacing: 0) {
                RemotePreview(file: file, chat: chat)
                    .frame(height: 190, alignment: .top)
                    .clipped()
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                HStack(spacing: 10) {
                    Image(systemName: "scribble.variable").font(.title3).foregroundStyle(Color.accentColor)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(file.name).lineLimit(1)
                        Text("Doodle · Tap to open").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "arrow.up.left.and.arrow.down.right").font(.caption).foregroundStyle(.secondary)
                }
                .padding(12)
            }
            .background(Color(uiColor: .secondarySystemBackground))
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.12)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel("Open doodle: " + file.name)
        .accessibilityIdentifier("report-card")
        .fullScreenCover(isPresented: $opening) { MobileLinkedFileViewer(file: file, chat: chat) }
    }
}
