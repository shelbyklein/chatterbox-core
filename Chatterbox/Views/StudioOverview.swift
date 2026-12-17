import SwiftUI
import UniformTypeIdentifiers

// The Studios page: a column of Studios on the left (Activity at the top, then Pinned),
// and on the right either the pinned sessions as large previews or one Studio's inspector.
// Selecting a card or row only changes what this page shows; opening it selects the session.

/// Where a Studio session stands, in the order that matters most.
enum StudioSessionStatus: String {
    case needsYou = "Needs you", working = "Working", review = "Ready to review", idle = "Idle"

    var color: Color {
        switch self {
        case .needsYou: .attention
        case .working: .blue
        case .review: .green
        case .idle: .secondary
        }
    }
}

/// What a Studio session's card says about it, all from the chat itself: its state, the start of
/// its latest reply, and when its newest image arrived.
@MainActor
struct StudioSessionSummary {
    let status: StudioSessionStatus
    let note: String
    let lastActivity: Date
    let imageDate: Date?

    init(_ session: ChatSession, unread: Bool? = nil, includeImageDate: Bool = true) {
        let unread = unread ?? Attention.shared.unread.contains(session.id)
        if session.isWaitingOnYou { status = .needsYou }
        else if session.isRunning || session.hasBackgroundWork { status = .working }
        else if unread { status = .review }
        else { status = .idle }
        note = Self.note(session, limit: 120)
        lastActivity = session.lastActivity
        imageDate = includeImageDate ? Self.imageDate(session) : nil
    }

    /// The first sentence of the latest finished reply.
    static func note(_ session: ChatSession, limit: Int) -> String {
        if let summary = session.listSummary { return summary.reply.map { String($0.prefix(limit)) } ?? "No replies yet" }
        guard let text = session.items.last(where: { $0.kind == .assistant && $0.phase == .final && !$0.text.isEmpty })?.text
        else { return "No replies yet" }
        return ChatSession.firstSentence(of: text, limit: limit) ?? "Open to view the conversation"
    }

    /// When the row holding the newest image was added.
    static func imageDate(_ session: ChatSession) -> Date? {
        if let summary = session.listSummary { return summary.imageDate }
        guard let url = session.latestThumbnailURL() else { return nil }
        let row = session.items.last { item in
            item.attachments?.contains { $0.url == url } == true || item.text.contains(url.path) || item.text.contains(url.lastPathComponent)
        }
        return row?.timestamp
    }
}

/// Which entry is chosen in Home's left column: the Desk (DeskView.swift), Pinned, or a Studio.
enum StudioSelection: Hashable {
    case desk, pinned, studio(UUID)

    init(_ raw: String) { self = raw == "desk" ? .desk : UUID(uuidString: raw).map(StudioSelection.studio) ?? .pinned }
    var raw: String {
        switch self {
        case .desk: "desk"
        case .pinned: "pinned"
        case .studio(let id): id.uuidString
        }
    }

    /// Where ChatHomeView keeps the choice.
    static let key = "macStudioSelection"
    static var saved: StudioSelection { StudioSelection(AppPreferences.defaults.string(forKey: key) ?? "pinned") }
    static func save(_ selection: StudioSelection) { AppPreferences.defaults.set(selection.raw, forKey: key) }
}

struct ChatHomeView: View {
    @Environment(AppModel.self) private var model
    @State private var search = ""
    @State private var filter: HomeThreadFilter = .all
    /// Asks for a name and makes a Studio (ContentView owns that sheet).
    var newStudio: () -> Void = {}
    /// A thread's context menu, the same as the sidebar's.
    let menu: (ChatSession) -> AnyView

    @AppStorage("macStudioSelection") private var savedSelection = "pinned"
    /// Each Studio's inspected session, as "studio=session" pairs.
    @AppStorage("macStudioInspected") private var savedInspected = ""
    /// A Studio as its session list and inspector, or as cards across the page.
    @AppStorage("macStudioLayout") private var layout = "list"
    @AppStorage("macStudioCardColumns") private var cardColumns = 4.0

    /// A Studio that no longer exists falls back to Pinned.
    private var selection: StudioSelection {
        let saved = StudioSelection(savedSelection)
        if case .studio(let id) = saved, !model.activeStudios.contains(where: { $0.id == id }) { return .pinned }
        return saved
    }
    private var selectedStudio: Studio? {
        if case .studio(let id) = selection { return model.activeStudios.first { $0.id == id } }
        return nil
    }

    var body: some View {
        HStack(spacing: 0) {
            StudioColumn(selection: selection, newStudio: newStudio) { savedSelection = $0.raw }
                .frame(width: 230)
            Divider()
            if selection == .desk {
                DeskView()
            } else {
            VStack(spacing: 0) {
                header.padding(.horizontal, 28).padding(.top, 24).padding(.bottom, 16)
                Divider()
                if let studio = selectedStudio {
                    if layout == "cards" {
                        StudioCards(sessions: sessions(in: studio), columns: Int(cardColumns), menu: menu) { session in
                            // Click a card to see it in the inspector; double-click opens its chat.
                            setInspected(session.id, in: studio.id)
                            withAnimation(.smooth(duration: 0.2)) { layout = "list" }
                        }
                    } else {
                        StudioInspector(studio: studio, sessions: sessions(in: studio), inspected: inspectedBinding(studio), menu: menu)
                    }
                } else {
                    PinnedSheet(groups: pinnedGroups, filtering: isFiltering, menu: menu) { session in
                        guard let id = session.record.studioID else { return }
                        setInspected(session.id, in: id)
                        withAnimation(.smooth(duration: 0.2)) { savedSelection = StudioSelection.studio(id).raw }
                    }
                }
            }
            }
        }
        // The window's theme (Settings → Appearance), else the system's window color.
        .background(Theme.currentBackground ?? Color(nsColor: .windowBackgroundColor))
        // Studios returns here, not to a session, until one is opened again.
        .onAppear { model.rememberStudiosOverview() }
        .accessibilityLabel(selection == .desk ? "Desk" : selectedStudio.map { "Studio \($0.name)" } ?? "Pinned Studio sessions")
    }

    private var isFiltering: Bool { !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || filter != .all }

    private var header: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                Text(selectedStudio?.name ?? "Studios").font(.largeTitle.weight(.bold)).lineLimit(1)
                if selectedStudio == nil {
                    Text("Pinned").font(.title3).foregroundStyle(.secondary)
                }
                Spacer()
                if let studio = selectedStudio {
                    Button("Instructions", systemImage: "doc.text") { model.editingStudioInstructions = studio.id }
                        .help("Edit \(studio.name)'s instructions")
                    Button("Tools", systemImage: "wrench.and.screwdriver") { model.editingStudioTools = studio.id }
                        .help("What \(studio.name)'s sessions can use: MCP servers, connectors and skills")
                    Button("New Session", systemImage: "plus") {
                        model.askNewChat(in: studio)
                        model.showingHome = false
                    }
                    .help("New session in \(studio.name)")
                }
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 16) { searchField; filterPicker.frame(width: 300); layoutControls }
                VStack(alignment: .leading, spacing: 10) { searchField; HStack(spacing: 16) { filterPicker; layoutControls } }
            }
        }
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField(selectedStudio.map { "Search \($0.name)" } ?? "Search pinned sessions", text: $search).textFieldStyle(.plain)
        }.padding(9).background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 8))
    }
    /// List or Cards for a Studio; with Cards, how many to a row (6 small to 2 large).
    @ViewBuilder private var layoutControls: some View {
        if selectedStudio != nil {
            HStack(spacing: 10) {
                if layout == "cards" {
                    Image(systemName: "square.grid.3x3").font(.caption).foregroundStyle(.secondary)
                    // Left is more, smaller cards; right is fewer, larger ones.
                    Slider(value: Binding(get: { 8 - cardColumns }, set: { cardColumns = (8 - $0).rounded() }), in: 2...6, step: 1)
                        .frame(width: 120)
                        .help("\(Int(cardColumns)) cards to a row")
                        .accessibilityLabel("Card size")
                        .accessibilityValue("\(Int(cardColumns)) to a row")
                    Image(systemName: "square.grid.2x2").font(.callout).foregroundStyle(.secondary)
                }
                MonochromeIconToggle(
                    selection: $layout,
                    options: [
                        .init(value: "list", icon: "list.bullet.rectangle", label: "List", help: "Show the session list and inspector"),
                        .init(value: "cards", icon: "square.grid.2x2", label: "Cards", help: "Show the sessions as cards"),
                    ],
                    compact: false
                )
            }
        }
    }

    private var filterPicker: some View {
        Picker("Threads", selection: $filter) {
            ForEach(HomeThreadFilter.allCases) { Text($0.rawValue).tag($0) }
        }.pickerStyle(.segmented).labelsHidden().accessibilityLabel("Filter threads")
        #if DEBUG
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { MacHomeDebug.filter = $0 }
        #endif
    }

    /// A Studio's linked project(s) first, then its chats with their Sidechats, through the search and filter.
    private func sessions(in studio: Studio) -> [ChatSession] {
        let linked = model.linkedProjects(for: studio)
        let chats = model.sortedChats(in: studio).flatMap { [$0] + model.sidechats(of: $0) }
        return (linked + chats).filter { HomeThreads.matches($0, model, search: search, filter: filter) }
    }

    /// Pinned Studio sessions under their Studios, in Studio order, then pin order.
    private var pinnedGroups: [HomeThreadGroup] {
        let pinned = model.pinnedThreads.filter { $0.record.agentID == nil && $0.record.studioID != nil && HomeThreads.matches($0, model, search: search, filter: filter) }
        return model.activeStudios.compactMap { studio in
            let threads = pinned.filter { $0.record.studioID == studio.id }
            return threads.isEmpty ? nil : HomeThreadGroup(id: studio.id.uuidString, title: studio.name, threads: threads)
        }
    }

    private var inspectedMap: [String: String] {
        Dictionary(savedInspected.split(separator: ",").compactMap { pair -> (String, String)? in
            let parts = pair.split(separator: "=")
            return parts.count == 2 ? (String(parts[0]), String(parts[1])) : nil
        }, uniquingKeysWith: { _, last in last })
    }
    private func setInspected(_ session: UUID, in studio: UUID) {
        var map = inspectedMap
        map[studio.uuidString] = session.uuidString
        savedInspected = map.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: ",")
    }
    private func inspectedBinding(_ studio: Studio) -> Binding<UUID?> {
        Binding(get: { inspectedMap[studio.id.uuidString].flatMap(UUID.init) },
                set: { if let id = $0 { setInspected(id, in: studio.id) } })
    }
}

// MARK: - Left column

private struct StudioColumn: View {
    @Environment(AppModel.self) private var model
    let selection: StudioSelection
    let newStudio: () -> Void
    let select: (StudioSelection) -> Void
    @State private var draggingID: UUID?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // The same Working and New replies as the chat sidebar's, at the top as there.
            SidebarActivityStrip(showsEmptyState: true).padding(.horizontal, 12).padding(.top, 24).padding(.bottom, 4)
                #if DEBUG
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { MacHomeDebug.activity = $0 }
                #endif
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    // Home's first page: what needs you, work to place, and what's working.
                    let desk = DeskModel.shared.badgeCount(in: model)
                    entry(.desk, title: "Desk", count: nil, attention: desk, icon: "lamp.desk",
                          badgeHelp: "\(desk) waiting on you or to be placed")
                        .padding(.bottom, 12)
                    HStack {
                        Text("STUDIOS").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        Spacer()
                        Button { newStudio() } label: { Image(systemName: "plus") }
                            .buttonStyle(.borderless).help("New Studio").accessibilityLabel("New Studio")
                    }
                    .padding(.horizontal, 10).padding(.bottom, 6)
                    let pinned = model.pinnedThreads.filter { $0.record.agentID == nil && $0.record.studioID != nil }
                    let attentionByStudio = Self.attentionCounts(in: model)
                    entry(.pinned, title: "Pinned", count: pinned.count, attention: pinned.filter(Attention.shared.needsAttention).count, icon: "pin")
                    ForEach(model.activeStudios) { studio in
                        entry(.studio(studio.id), title: studio.name, count: model.chats(in: studio).count,
                              attention: attentionByStudio[studio.id, default: 0], icon: "paintpalette")
                            .opacity(draggingID == studio.id ? 0.35 : 1.0)
                            .onDrag {
                                draggingID = studio.id
                                return NSItemProvider(object: "studio-order:\(studio.id.uuidString)" as NSString)
                            }
                            .onDrop(of: [.plainText], delegate: StudioReorderDropDelegate(targetID: studio.id, model: model, draggingID: $draggingID))
                    }
                }
                .padding(.horizontal, 12).padding(.top, 12)
                .onHover { hovering in if hovering && draggingID != nil { draggingID = nil } }
            }
            .onDrop(of: [.plainText], delegate: StudioReorderDropDelegate(targetID: nil, model: model, draggingID: $draggingID))
        }
        .background(Color.primary.opacity(0.03))
        #if DEBUG
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { MacHomeDebug.column = $0 }
        #endif
    }

    /// Single-pass count of sessions needing attention per Studio.
    private static func attentionCounts(in model: AppModel) -> [UUID: Int] {
        var counts: [UUID: Int] = [:]
        for session in model.activeSessions {
            guard let sid = session.record.studioID, Attention.shared.needsAttention(session) else { continue }
            counts[sid, default: 0] += 1
        }
        return counts
    }

    private func entry(_ value: StudioSelection, title: String, count: Int?, attention: Int, icon: String, badgeHelp: String? = nil) -> some View {
        let selected = selection == value
        return Button { withAnimation(.smooth(duration: 0.2)) { select(value) } } label: {
            HStack(spacing: 8) {
                Image(systemName: selected && (value == .pinned || value == .desk) ? icon + ".fill" : icon).frame(width: 18).foregroundStyle(.secondary)
                Text(title).lineLimit(1)
                Spacer(minLength: 4)
                // As on the toolbar's Studios button: which Studio has something for you.
                if attention > 0 {
                    Text("\(attention)").font(.caption2.weight(.bold).monospacedDigit())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6).padding(.vertical, 1)
                        .background(Capsule().fill(Color.orange))
                        .help(badgeHelp ?? "\(attention) session\(attention == 1 ? "" : "s") waiting on you or with a new reply")
                }
                if let count { Text("\(count)").font(.caption.monospacedDigit()).foregroundStyle(.secondary) }
            }
            .padding(.horizontal, 10).padding(.vertical, 7)
            .background(selected ? SessionMarks.selectedFill : .clear, in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        #if DEBUG
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { MacHomeDebug.entries[value.raw] = $0 }
        #endif
    }
}

// MARK: - Pinned

private struct PinnedSheet: View {
    @Environment(AppModel.self) private var model
    let groups: [HomeThreadGroup]
    let filtering: Bool
    let menu: (ChatSession) -> AnyView
    let inspect: (ChatSession) -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 30) {
                ForEach(groups) { group in
                    VStack(alignment: .leading, spacing: 12) {
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Text(group.title).font(.title2.weight(.semibold))
                            Text(counts(group.threads)).font(.subheadline).foregroundStyle(.secondary)
                        }
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 210, maximum: 320), spacing: 24, alignment: .top)], alignment: .leading, spacing: 24) {
                            ForEach(group.threads) { session in
                                StudioPreviewCard(session: session, inspect: { inspect(session) }, open: { model.selectedID = session.id })
                                    .contextMenu { menu(session) }
                            }
                        }
                    }
                    #if DEBUG
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { MacHomeDebug.pinnedGroups[group.id] = $0 }
                    #endif
                }
                if groups.isEmpty {
                    ContentUnavailableView(filtering ? "No matching pinned sessions" : "No pinned Studio sessions", systemImage: "pin",
                                           description: Text(filtering ? "Try another search or choose All."
                                                             : "Right-click a session in any Studio and choose Pin to Top to see it here."))
                        .frame(maxWidth: .infinity).padding(.vertical, 80)
                }
            }
            .padding(28).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func counts(_ threads: [ChatSession]) -> String {
        let statuses = threads.map { StudioSessionSummary($0, includeImageDate: false).status }
        var parts = ["\(threads.count) pinned"]
        let needs = statuses.filter { $0 == .needsYou }.count
        let working = statuses.filter { $0 == .working }.count
        if needs > 0 { parts.append("\(needs) needs you") }
        if working > 0 { parts.append("\(working) working") }
        return parts.joined(separator: " · ")
    }
}

/// A pinned session: Project-card provider/activity header, then its image, title and note.
private struct StudioPreviewCard: View {
    let session: ChatSession
    let inspect: () -> Void
    let open: () -> Void
    @State private var hovered = false

    var body: some View {
        let summary = StudioSessionSummary(session, includeImageDate: false)
        let isProject = session.record.projectFolder != nil
        let displayTitle = isProject ? session.projectName : session.title
        Button { StudioClicks.handle(inspect: inspect, open: open) } label: { VStack(alignment: .leading, spacing: 8) {
            HStack {
                SessionProviderIcon(session: session)
                if isProject { StudioProjectBadge() }
                Spacer(minLength: 6)
                SessionActivityIndicator(session: session)
            }
            StudioPreviewImage(session: session, cornerRadius: 8)
                .aspectRatio(4 / 3, contentMode: .fit)
            VStack(alignment: .leading, spacing: 4) {
                Text(displayTitle).font(.headline).lineLimit(2)
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    StudioAttentionLabel(status: summary.status)
                    Spacer(minLength: 6)
                    Text(ShortAge.string(since: summary.lastActivity)).font(.caption.monospacedDigit()).foregroundStyle(Color.metadata)
                }
            }
            .padding(.horizontal, 2)
        }
        // A card: the image and its text together inside one panel.
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color.primary.opacity(hovered ? 0.08 : 0.055)))
        .overlay {
            // Studio's linked project: subtle accent border; waiting-on-you uses the status corner's yellow (!) icon.
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(
                    isProject ? Color.accentColor.opacity(hovered ? 0.65 : 0.38)
                        : Color.primary.opacity(hovered ? 0.28 : 0.1),
                    lineWidth: 1
                )
        }
        .contentShape(RoundedRectangle(cornerRadius: 14)) }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help("\(session.title) — \(summary.status.rawValue). Click to inspect, double-click to open.")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(session.title)
        .accessibilityValue("\(summary.status.rawValue), \(summary.note)")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(named: "Inspect", inspect)
        .accessibilityAction(named: "Open session", open)
        #if DEBUG
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { MacHomeDebug.cards[session.id] = $0 }
        #endif
    }
}

/// A Studio's sessions as cards across the page, `columns` to a row (2 to 6).
private struct StudioCards: View {
    @Environment(AppModel.self) private var model
    let sessions: [ChatSession]
    let columns: Int
    let menu: (ChatSession) -> AnyView
    let inspect: (ChatSession) -> Void

    var body: some View {
        ScrollView {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 24, alignment: .top), count: max(2, min(6, columns))),
                      alignment: .leading, spacing: 24) {
                ForEach(sessions) { session in
                    StudioPreviewCard(session: session, inspect: { inspect(session) }, open: { model.selectedID = session.id })
                        .contextMenu { menu(session) }
                }
            }
            .padding(32)
            .animation(.smooth(duration: 0.2), value: columns)
        }
        .overlay {
            if sessions.isEmpty {
                ContentUnavailableView("No sessions to show", systemImage: "paintpalette", description: Text("Try another search or choose All."))
            }
        }
    }
}

// MARK: - Inspector

private struct StudioInspector: View {
    @Environment(AppModel.self) private var model
    let studio: Studio
    let sessions: [ChatSession]
    @Binding var inspected: UUID?
    let menu: (ChatSession) -> AnyView

    /// The saved session if it's still listed, else the newest.
    private var current: ChatSession? { sessions.first { $0.id == inspected } ?? sessions.first }

    var body: some View {
        if sessions.isEmpty {
            ContentUnavailableView {
                Label("No sessions to show", systemImage: "paintpalette")
            } description: {
                Text(model.chats(in: studio).isEmpty ? "Start a session in \(studio.name) to see it here." : "Try another search or choose All.")
            } actions: {
                Button("New Session in \(studio.name)") { model.askNewChat(in: studio); model.showingHome = false }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            HStack(alignment: .top, spacing: 0) {
                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(sessions) { session in
                            InspectorRow(session: session, selected: session.id == current?.id) {
                                withAnimation(.smooth(duration: 0.15)) { inspected = session.id }
                            } open: { model.selectedID = session.id }
                            .contextMenu { menu(session) }
                        }
                    }.padding(16)
                }
                .frame(width: 320)
                Divider()
                if let current { InspectorDetail(session: current) }
            }
            #if DEBUG
            .onChange(of: current?.id, initial: true) { MacHomeDebug.inspected = current?.id }
            .onChange(of: sessions.map(\.id), initial: true) { MacHomeDebug.listed = sessions.map(\.id) }
            #endif
        }
    }
}

private struct InspectorRow: View {
    let session: ChatSession
    let selected: Bool
    let inspect: () -> Void
    let open: () -> Void
    @State private var hovered = false

    var body: some View {
        let summary = StudioSessionSummary(session, includeImageDate: false)
        let isProject = session.record.projectFolder != nil
        let displayTitle = isProject ? session.projectName : session.title
        Button { StudioClicks.handle(inspect: inspect, open: open) } label: { HStack(alignment: .top, spacing: 12) {
            StudioPreviewImage(session: session, cornerRadius: 8, small: true).frame(width: 58, height: 58)
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    SessionProviderIcon(session: session)
                    if isProject { StudioProjectBadge() }
                    Spacer(minLength: 6)
                    SessionActivityIndicator(session: session)
                }
                Text(displayTitle).font(.body.weight(.semibold)).lineLimit(1)
                StudioAttentionLabel(status: summary.status)
                Text(summary.note).font(.caption).foregroundStyle(Color.metadata).lineLimit(2)
                Text(ShortAge.string(since: summary.lastActivity)).font(.caption2).foregroundStyle(Color.metadata)
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        // Selected: the accent tint; needs you: the leading bar (SessionMarks), not an outline.
        .background(selected ? SessionMarks.selectedFill : hovered ? Color.primary.opacity(0.06) : .clear, in: RoundedRectangle(cornerRadius: 10))
        .needsYouBar(summary.status == .needsYou)
        .contentShape(Rectangle()) }
        .buttonStyle(.plain)
        .padding(.leading, session.record.sidechatOf != nil ? 20 : 0)
        .onHover { hovered = $0 }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(session.title)
        .accessibilityValue("\(summary.status.rawValue), \(summary.note)")
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction(named: "Inspect", inspect)
        .accessibilityAction(named: "Open session", open)
        #if DEBUG
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { MacHomeDebug.cards[session.id] = $0 }
        #endif
    }
}

private struct InspectorDetail: View {
    @Environment(AppModel.self) private var model
    let session: ChatSession
    private let appearance = ReaderStyleSettings()
    /// The session's newest image, or a grid of all of them.
    /// "latest", "images" or "files".
    @AppStorage("macStudioInspectorShows") private var shows = "latest"
    @State private var hasLoadedImage = false

    var body: some View {
        let summary = StudioSessionSummary(session)
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                SessionProviderIcon(session: session, size: 19)
                    .alignmentGuide(.firstTextBaseline, computeValue: SidebarRow.centerOnTextLine)
                Text(session.title).font(.title2.weight(.semibold)).lineLimit(2)
                Spacer(minLength: 12)
                SessionActivityIndicator(session: session)
                    .alignmentGuide(.firstTextBaseline, computeValue: SidebarRow.centerOnTextLine)
            }
            // Without an image, a short placeholder rather than an empty stage.
            let hasImage = hasLoadedImage || ThreadThumbnails.shared.images[session.id] != nil || ThreadThumbnails.shared.largeImages[session.id] != nil
            if hasImage {
            }
            Picker("Show", selection: $shows) {
                if hasImage { Text("Latest").tag("latest"); Text("All Images").tag("images") } else { Text("Preview").tag("latest") }
                Text("Files").tag("files")
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
            .help("The newest image, or every image or file this session made or shared")
            if shows == "files" {
                SessionFileGrid(session: session)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 12))
            } else if hasImage && shows == "images" {
                SessionImageGrid(session: session)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 12))
            } else {
            StudioPreviewImage(session: session, cornerRadius: 12, fit: true)
                .frame(maxWidth: .infinity, maxHeight: hasImage ? .infinity : 200)
                .overlay(alignment: .topTrailing) {
                    if let date = summary.imageDate {
                        Text("Image from \(ShortAge.string(since: date)) ago").font(.caption)
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
                            .foregroundStyle(.white).padding(10)
                    }
                }
                #if DEBUG
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { MacHomeDebug.preview = $0 }
                #endif
            }
            if !hasImage { Spacer(minLength: 0) }
            Divider()
            VStack(alignment: .leading, spacing: 6) {
                StudioAttentionLabel(status: summary.status)
                Text(StudioSessionSummary.note(session, limit: 320)).font(.body).lineLimit(4).textSelection(.enabled)
                HStack {
                    Text("Last active \(summary.lastActivity.formatted(.relative(presentation: .named))) · \(session.record.provider.label)")
                        .font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    Button("Open Session") { model.selectedID = session.id }
                        .keyboardShortcut(.defaultAction)
                        #if DEBUG
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { MacHomeDebug.openChat = $0 }
                        #endif
                }
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task(id: ThreadThumbnails.key(session)) {
            hasLoadedImage = await ThreadThumbnails.shared.load(session) != nil
        }
    }
}

// MARK: - Shared pieces

/// One click inspects a card or row; the second click of a double-click opens its chat.
@MainActor enum StudioClicks {
    static func handle(inspect: () -> Void, open: () -> Void) {
        if (NSApp.currentEvent?.clickCount ?? 1) >= 2 { open() } else { inspect() }
    }
}

/// A session's newest image on a dark panel, large when there's room; its agent's icon otherwise.
private struct StudioPreviewImage: View {
    let session: ChatSession
    var cornerRadius: CGFloat
    var small = false
    /// Show the whole image rather than filling the frame.
    var fit = false
    @State private var loadedSmall: NSImage?
    @State private var loadedLarge: NSImage?
    private var thumbnails: ThreadThumbnails { .shared }

    var body: some View {
        let smallImg = thumbnails.images[session.id] ?? loadedSmall
        let largeImg = thumbnails.largeImages[session.id] ?? loadedLarge
        let image = small ? smallImg : (largeImg ?? smallImg)
        // The panel takes the offered size; the image fills or fits inside it, never past it.
        Color.primary.opacity(0.07).overlay {
            if let image {
                Image(nsImage: image).resizable().interpolation(.high)
                    .aspectRatio(contentMode: fit ? .fit : .fill)
                    .padding(fit ? 12 : 0)
                    .accessibilityLabel("Latest image in \(session.title)")
            } else {
                VStack(spacing: 10) {
                    SessionProviderIcon(session: session, size: small ? 24 : 40)
                    if fit { Text("No image yet").font(.callout).foregroundStyle(.secondary) }
                }
            }
        }
        .clipped()
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .task(id: "\(small)|\(ThreadThumbnails.key(session))") {
            loadedSmall = await thumbnails.load(session)
            if !small {
                loadedLarge = await thumbnails.loadLarge(session)
                #if DEBUG
                if fit, let size = loadedLarge?.size { MacHomeDebug.previewPixels = size }
                #endif
            }
        }
    }
}

/// Only states requiring action need text; activity itself lives in the top-right indicator.
private struct StudioAttentionLabel: View {
    let status: StudioSessionStatus
    var body: some View {
        if status == .needsYou || status == .review {
            Text(status == .review ? "New reply" : status.rawValue)
                .font(.caption.weight(.medium))
                .foregroundStyle(status == .needsYou ? Color.attention : .blue)
        }
    }
}
