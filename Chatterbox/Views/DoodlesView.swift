import AppKit
import SwiftUI
import WebKit

/// Doodles, in the chat's place beside the sidebar (plans/doodles-mac.md): the pages agents made
/// on both Macs as pictures, or one of them open.
struct DoodlesView: View {
    var doodles = Doodles.shared

    var body: some View {
        Group {
            if let entry = doodles.opened {
                DoodleViewer(entry: entry, doodles: doodles).id(entry.id)
            } else {
                DoodleGrid(doodles: doodles)
            }
        }
        // This Mac's list says when it changes; the other Mac's is asked while the page is up.
        .task {
            while !Task.isCancelled {
                await doodles.refresh()
                try? await Task.sleep(for: .seconds(30))
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await doodles.refresh() }
        }
    }
}

extension Doodles {
    /// A web link clicked in a page: the browser (tests listen instead).
    static var openLink: (URL) -> Void = { NSWorkspace.shared.open($0) }

    /// The Mac's nickname, when it has one.
    static func name(_ computer: String) -> String { ComputerNames.shared.displayName(for: computer, fallback: computer) }

    static func when(_ date: Date, now: Date = Date()) -> String {
        let calendar = Calendar.current
        if now.timeIntervalSince(date) < 60 { return "Just now" }
        if calendar.isDate(date, inSameDayAs: now) { return relative.localizedString(for: date, relativeTo: now) }
        if calendar.isDate(date, inSameDayAs: now.addingTimeInterval(-86400)) { return "Yesterday" }
        return calendar.isDate(date, equalTo: now, toGranularity: .year)
            ? date.formatted(.dateTime.month(.abbreviated).day()) : date.formatted(.dateTime.month(.abbreviated).day().year())
    }
    private static let relative: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter(); f.unitsStyle = .short; return f
    }()

    static func label(_ version: Companion.Report.Version) -> String {
        let day = Calendar.current.isDateInToday(version.at) ? "Today"
            : Calendar.current.isDateInYesterday(version.at) ? "Yesterday" : when(version.at)
        return "Version \(version.number) \u{00B7} \(day) \(version.at.formatted(date: .omitted, time: .shortened))"
    }

    /// Its chat in the window: this Mac's session, or the other Mac's thread the way the sidebar opens one.
    func openChat(_ entry: Entry, in model: AppModel) {
        guard let chat = entry.report.chat else { return }
        if entry.isHere {
            if let session = model.session(id: chat) { model.openInCurrentSidebar(session) }
            return
        }
        // The other Mac's threads show beside these sidebars only.
        if !model.showingActivity, !model.showingHubs, !model.showingChatsSidebar, !model.showingAgentsSidebar { model.showView(.chats) }
        StudioClient.shared.openRemoteThread(chat)
        model.selectedID = nil
    }

    func canOpenChat(_ entry: Entry, in model: AppModel) -> Bool {
        guard let chat = entry.report.chat else { return false }
        return entry.isHere ? model.session(id: chat) != nil : StudioClient.shared.directory.contains { $0.chat == chat }
    }

    func showInFinder(_ entry: Entry) {
        guard let path = path(entry) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }
    func isInFinder(_ entry: Entry) -> Bool { path(entry).map { FileManager.default.fileExists(atPath: $0) } ?? false }
}

// MARK: - The cards

private struct DoodleGrid: View {
    let doodles: Doodles
    @Environment(AppModel.self) private var model
    @AppStorage("macDoodlesBySpace", store: AppPreferences.defaults) private var bySpace = true
    @State private var query = ""
    @State private var removing: Doodles.Entry?
    @State private var problem: String?
    /// The one just closed, to come back to its place in the page.
    @SceneStorage("doodlesLastOpened") private var lastOpened = ""

    var body: some View {
        let all = doodles.entries, matches = Doodles.matching(all, query)
        VStack(alignment: .leading, spacing: 0) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    title(all, matches)
                    Spacer(minLength: 12)
                    search.frame(width: 200)
                    order
                }
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 12) { title(all, matches); Spacer(minLength: 0); order }
                    search
                }
            }
            .padding(.horizontal, 24).padding(.top, 20).padding(.bottom, 12)
            if let line = awayLine {
                Label(line, systemImage: doodles.away == .outdated ? "arrow.down.circle" : "wifi.slash")
                    .font(.callout).foregroundStyle(.secondary)
                    .padding(.horizontal, 24).padding(.bottom, 10)
                    .accessibilityIdentifier("doodles-away")
            }
            if matches.isEmpty { empty(all).frame(maxWidth: .infinity, maxHeight: .infinity) }
            else { grid(Doodles.sections(matches, bySpace: bySpace)) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityIdentifier("doodles-view")
        .confirmationDialog("Remove \u{201C}\(removing?.report.title ?? "")\u{201D} from Doodles\(removing.map { doodles.other == nil ? "" : " on the \(Doodles.name($0.computer))" } ?? "")?",
                            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing) { entry in
            Button("Remove from Doodles", role: .destructive) { change(entry, removed: true) }
        } message: { _ in Text("Its saved versions are deleted. The file itself stays where it is.") }
        .alert("Couldn\u{2019}t change the doodle", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(problem ?? "") }
    }

    private func title(_ all: [Doodles.Entry], _ matches: [Doodles.Entry]) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text("Doodles").font(.title.weight(.bold))
            if !all.isEmpty {
                Text(matches.count == all.count ? "\(all.count)" : "\(matches.count) of \(all.count)").foregroundStyle(.secondary)
            }
        }
        .fixedSize()
    }

    private var search: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Search doodles", text: $query).textFieldStyle(.plain).accessibilityIdentifier("doodles-search")
            if !query.isEmpty {
                Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
    }

    private var order: some View {
        Picker("Order", selection: $bySpace) {
            Text("By Space").tag(true)
            Text("Newest First").tag(false)
        }
        .labelsHidden().fixedSize()
        .help("How the doodles are ordered")
        .accessibilityIdentifier("doodles-order")
    }

    private var awayLine: String? {
        guard let other = doodles.other, let away = doodles.away else { return nil }
        let name = Doodles.name(other)
        return away == .outdated ? "The \(name) needs the latest Chatterbox before its doodles show here."
            : "Can\u{2019}t reach the \(name) right now. Doodles you\u{2019}ve opened from it still work."
    }

    @ViewBuilder private func empty(_ all: [Doodles.Entry]) -> some View {
        if !all.isEmpty { ContentUnavailableView.search(text: query) }
        else if !doodles.loaded { ProgressView() }
        else {
            ContentUnavailableView("No Doodles Yet", systemImage: "scribble.variable",
                                   description: Text("When an agent makes a page for you, like a report, a mockup or a little game, it shows up here."))
        }
    }

    private func grid(_ sections: [(title: String, entries: [Doodles.Entry])]) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 200, maximum: 300), spacing: 16, alignment: .top)], alignment: .leading, spacing: 16) {
                    ForEach(sections, id: \.title) { section in
                        Section {
                            ForEach(section.entries) { card($0) }
                        } header: {
                            Text(section.title).font(.headline).foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 8)
                                .accessibilityAddTraits(.isHeader)
                        }
                    }
                }
                .padding(.horizontal, 24).padding(.bottom, 24)
            }
            .accessibilityIdentifier("doodles-grid")
            .onAppear { if !lastOpened.isEmpty { proxy.scrollTo(lastOpened, anchor: .center) } }
        }
    }

    private func card(_ entry: Doodles.Entry) -> some View {
        DoodleCard(entry: entry, doodles: doodles) {
            lastOpened = entry.id
            doodles.open = .init(id: entry.id)
        }
        .id(entry.id)
        .contextMenu {
            Button(entry.report.pinned ? "Unpin" : "Pin", systemImage: entry.report.pinned ? "pin.slash" : "pin") { change(entry, pinned: !entry.report.pinned) }
            if doodles.canOpenChat(entry, in: model) {
                Button("Open Chat", systemImage: "text.bubble") { doodles.openChat(entry, in: model) }
            }
            if doodles.isInFinder(entry) {
                Button("Show in Finder", systemImage: "folder") { doodles.showInFinder(entry) }
            }
            Divider()
            Button("Remove from Doodles\u{2026}", systemImage: "trash", role: .destructive) { removing = entry }
        }
    }

    private func change(_ entry: Doodles.Entry, pinned: Bool? = nil, removed: Bool? = nil) {
        Task {
            do { try await doodles.change(entry, pinned: pinned, removed: removed) }
            catch { problem = error.localizedDescription }
        }
    }
}

private struct DoodleCard: View {
    let entry: Doodles.Entry
    let doodles: Doodles
    let open: () -> Void
    @State private var hovered = false

    var body: some View {
        let report = entry.report, isNew = doodles.isNew(entry)
        Button(action: open) {
            VStack(alignment: .leading, spacing: 0) {
                picture
                Divider()
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(report.title).font(.body.weight(.semibold)).lineLimit(1)
                        if isNew { Circle().fill(Color.accentColor).frame(width: 8, height: 8) }
                    }
                    Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                .padding(.horizontal, 11).padding(.vertical, 9)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(Color.primary.opacity(hovered ? 0.07 : 0.03))
            .clipShape(RoundedRectangle(cornerRadius: 11))
            .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(Color.primary.opacity(hovered ? 0.22 : 0.12)))
            .contentShape(RoundedRectangle(cornerRadius: 11))
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help([report.title, entry.place, report.chatTitle ?? "", report.name].filter { !$0.isEmpty }.joined(separator: "\n"))
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel([report.title, isNew ? "New" : "", detail].filter { !$0.isEmpty }.joined(separator: ", "))
        .accessibilityAction { open() }
        .accessibilityIdentifier("doodle-card")
        .onAppear { doodles.pictures.appeared(entry) }
        .onDisappear { doodles.pictures.disappeared(entry) }
        .onChange(of: entry) { old, new in
            guard DoodlePictures.name(old) != DoodlePictures.name(new) else { return }
            doodles.pictures.disappeared(old)
            doodles.pictures.appeared(new)
        }
    }

    private var detail: String {
        let report = entry.report
        return [Doodles.when(report.updated), report.versions.count > 1 ? "Version \(report.latest?.number ?? 1)" : nil,
                doodles.other == nil ? nil : Doodles.name(entry.computer)].compactMap { $0 }.joined(separator: " \u{00B7} ")
    }

    private var picture: some View {
        Color.clear
            .aspectRatio(DoodleDrawer.size.width / DoodleDrawer.size.height, contentMode: .fit)
            .overlay(alignment: .top) {
                if let image = doodles.pictures.image(entry) {
                    Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
                } else {
                    Image(systemName: "scribble.variable").font(.system(size: 30)).foregroundStyle(.tertiary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color.primary.opacity(0.04))
                }
            }
            .clipped()
    }
}

// MARK: - One of them, open

private struct DoodleViewer: View {
    let entry: Doodles.Entry
    let doodles: Doodles
    @Environment(AppModel.self) private var model
    @State private var shown: Shown?
    @State private var problem: String?
    /// Under the bar: a saved copy is showing, or something didn't work.
    @State private var note: String?
    @State private var attempt = 0
    @State private var publishing = false
    @State private var published: SnippetResult?
    /// The chat takes the keyboard's shortcuts only while you're typing in it.
    @State private var chatActive = false

    private struct Shown: Equatable {
        let version: Companion.Report.Version
        let file: URL
        /// The same page in a file named after it, to share or open elsewhere.
        let named: URL?
    }
    private struct Request: Equatable { let version: Companion.Report.Version?; let attempt: Int }

    /// The one asked for: picked in the menu, or its newest.
    private var wanted: Companion.Report.Version? {
        doodles.open?.version.flatMap { number in entry.report.versions.first { $0.number == number } } ?? entry.report.latest
    }

    var body: some View {
        VStack(spacing: 0) {
            bar
            Divider()
            if let line = note ?? earlier {
                HStack(spacing: 10) {
                    Text(line).foregroundStyle(.secondary)
                    if note == nil { Button("Show Newest") { doodles.open?.version = nil }.buttonStyle(.link) }
                }
                .font(.callout).frame(maxWidth: .infinity).padding(.vertical, 7).padding(.horizontal, 16)
                .accessibilityIdentifier("doodle-note")
                Divider()
            }
            page
        }
        .overlay(alignment: .bottomTrailing) { chat }
        .task(id: Request(version: wanted, attempt: attempt)) { await load() }
        .alert(published?.title ?? "", isPresented: Binding(get: { published != nil }, set: { if !$0 { published = nil } }), presenting: published) { result in
            if let link = result.link { Button("Open Link") { NSWorkspace.shared.open(link) } }
            Button("OK", role: .cancel) {}
        } message: { Text($0.message) }
        .accessibilityIdentifier("doodle-viewer")
    }

    private var earlier: String? {
        guard let shown, let latest = entry.report.latest, shown.version == wanted, shown.version.number < latest.number else { return nil }
        return "This is an earlier version. The newest is version \(latest.number)."
    }

    private var bar: some View {
        HStack(spacing: 14) {
            Button { doodles.open = nil } label: { Label("Doodles", systemImage: "chevron.left") }
                .help("Back to all doodles (\u{2318}[)")
                .keyboardShortcut("[", modifiers: .command)
                .fixedSize()
            Text(entry.report.title).font(.headline).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                .help(entry.report.title)
            Menu {
                Picker("Versions", selection: Binding(get: { shown?.version.number ?? wanted?.number ?? 0 },
                                                      set: { doodles.open?.version = $0 == entry.report.latest?.number ? nil : $0 })) {
                    ForEach(entry.report.versions.reversed()) { Text(Doodles.label($0)).tag($0.number) }
                }
                .pickerStyle(.inline).labelsHidden()
            } label: {
                Text((shown?.version ?? wanted).map(Doodles.label) ?? "")
            }
            .fixedSize()
            .help("Its versions")
            .accessibilityIdentifier("doodle-versions")
            Button { change(pinned: !entry.report.pinned) } label: { Image(systemName: entry.report.pinned ? "pin.fill" : "pin") }
                .help(entry.report.pinned ? "Unpin" : "Pin: keeps it at the top of Doodles")
                .accessibilityLabel(entry.report.pinned ? "Unpin" : "Pin")
            if let named = shown?.named {
                ShareLink(item: named) { Image(systemName: "square.and.arrow.up") }
                    .help("Share it as one file, pictures included").accessibilityLabel("Share")
            }
            Menu {
                if doodles.canOpenChat(entry, in: model) { Button("Open Chat", systemImage: "text.bubble") { doodles.openChat(entry, in: model) } }
                if let named = shown?.named { Button("Open in Browser", systemImage: "safari") { NSWorkspace.shared.open(named) } }
                if doodles.isInFinder(entry) { Button("Show in Finder", systemImage: "folder") { doodles.showInFinder(entry) } }
                if let named = shown?.named {
                    Divider()
                    Button("Publish Public Link") { publish(named, privately: false) }.disabled(publishing)
                    Button("Publish Private Link") { publish(named, privately: true) }.disabled(publishing)
                }
            } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .help("More").accessibilityLabel("More").accessibilityIdentifier("doodle-more")
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 16).padding(.vertical, 9)
        .background(.bar)
    }

    @ViewBuilder private var page: some View {
        if let shown {
            DoodlePage(file: shown.file).accessibilityIdentifier("doodle-page")
        } else if let problem {
            VStack(spacing: 14) {
                Text(problem).multilineTextAlignment(.center).foregroundStyle(.secondary)
                Button("Try Again") { self.problem = nil; attempt += 1 }
            }
            .padding(40).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VStack(spacing: 12) {
                if let done = wanted.flatMap({ doodles.progress[Doodles.key(entry, $0)] }) { ProgressView(value: done).frame(width: 220) }
                else { ProgressView() }
                if !entry.isHere { Text("Getting it from the \(Doodles.name(entry.computer))\u{2026}").foregroundStyle(.secondary) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    /// This Mac's chat that made it, folded to its bubble until you open it.
    @ViewBuilder private var chat: some View {
        if entry.isHere, let session = entry.report.chat.flatMap({ model.session(id: $0) }), session.record.archivedAt == nil {
            FloatingChat(session: session, storageKey: "doodleFloatingChatCollapsed", startsCollapsed: true,
                         tile: CommandCenterTileContext(isActive: chatActive, activate: { chatActive = true })) {
                doodles.openChat(entry, in: model)
            }
            .padding(16)
        }
    }

    private func load() async {
        guard let wanted else { return }
        problem = nil
        do {
            try await show(wanted)
            note = nil
        } catch {
            guard !Task.isCancelled else { return }
            // Its Mac is away: the newest copy here, unless an earlier page is already up.
            if shown == nil, doodles.open?.version == nil, let copy = doodles.newestCopy(entry) { try? await show(copy) }
            guard let shown else { problem = message(error); return }
            note = Doodles.reason(error) == .offline && !(error is Doodles.Problem)
                ? "Can\u{2019}t reach the \(Doodles.name(entry.computer)). This is version \(shown.version.number), saved here." : message(error)
        }
    }

    private func message(_ error: Error) -> String {
        if case .remote = error as? StudioLinkError { return "Couldn\u{2019}t get it from the \(Doodles.name(entry.computer)). Try again." }
        return error.localizedDescription
    }

    private func show(_ version: Companion.Report.Version) async throws {
        let file = try await doodles.page(entry, version), entry = entry
        let named = await Task.detached { Doodles.named(file, entry, version) }.value
        try Task.checkCancellation()
        shown = Shown(version: version, file: file, named: named)
        doodles.sawVersion(version, of: entry)
    }

    private func change(pinned: Bool) {
        Task {
            do { try await doodles.change(entry, pinned: pinned) }
            catch { note = "Couldn\u{2019}t \(pinned ? "pin" : "unpin") it: \(message(error))" }
        }
    }

    private func publish(_ file: URL, privately: Bool) {
        publishing = true
        Task {
            published = await SnippetResult.publish(file, privately: privately)
            publishing = false
        }
    }
}

/// The page itself: keeps nothing between openings, reads no other file, and opens web links in
/// the browser. A new version takes the old one's place where you were reading.
private struct DoodlePage: NSViewRepresentable {
    let file: URL

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> Container {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator
        view.uiDelegate = context.coordinator
        view.allowsMagnification = true
        context.coordinator.load(file, in: view)
        return Container(view)
    }

    func updateNSView(_ container: Container, context: Context) {
        if context.coordinator.file != file { context.coordinator.load(file, in: container.web) }
    }

    static func dismantleNSView(_ container: Container, coordinator: Coordinator) {
        // A game's sound and timers end with the page.
        container.web.stopLoading()
        container.web.navigationDelegate = nil
        container.web.uiDelegate = nil
        container.web.loadHTMLString("", baseURL: nil)
    }

    /// WebKit's layers stay in an AppKit-owned tree, like the previews in replies (HTMLPreview).
    final class Container: NSView {
        let web: WKWebView
        init(_ web: WKWebView) {
            self.web = web
            super.init(frame: .zero)
            wantsLayer = true
            layer?.masksToBounds = true
            web.frame = bounds
            web.autoresizingMask = [.width, .height]
            addSubview(web)
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    }

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        private(set) var file: URL?
        private var scroll: (x: Double, y: Double)?

        func load(_ page: URL, in view: WKWebView) {
            let updating = file != nil
            file = page
            guard updating else { view.loadFileURL(page, allowingReadAccessTo: page); return }
            view.evaluateJavaScript("[window.scrollX, window.scrollY]") { [weak self, weak view] place, _ in
                guard let self, let view, self.file == page else { return }
                if let place = place as? [Double], place.count == 2 { self.scroll = (place[0], place[1]) }
                view.loadFileURL(page, allowingReadAccessTo: page)
            }
        }

        func webView(_ view: WKWebView, didFinish navigation: WKNavigation!) {
            guard let scroll else { return }
            self.scroll = nil
            view.evaluateJavaScript("window.scrollTo(\(scroll.x), \(scroll.y))", completionHandler: nil)
        }

        func webViewWebContentProcessDidTerminate(_ view: WKWebView) { if let file { view.loadFileURL(file, allowingReadAccessTo: file) } }

        /// Links inside the page (a table of contents) move it; a clicked web link opens in the
        /// browser; anything else leaves the page alone.
        func webView(_ view: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
            guard let url = action.request.url else { return decisionHandler(.cancel) }
            if let frame = action.targetFrame, !frame.isMainFrame || url.scheme == "about" || url.isFileURL && url.path == file?.path { return decisionHandler(.allow) }
            if action.navigationType == .linkActivated { Self.openOutside(url) }
            decisionHandler(.cancel)
        }

        func webView(_ view: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction,
                     windowFeatures: WKWindowFeatures) -> WKWebView? {
            if let url = action.request.url { Self.openOutside(url) }
            return nil
        }

        private static func openOutside(_ url: URL) {
            if ["http", "https", "mailto"].contains(url.scheme?.lowercased() ?? "") { Doodles.openLink(url) }
        }
    }
}
