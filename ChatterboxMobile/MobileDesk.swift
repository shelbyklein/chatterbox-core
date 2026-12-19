import PhotosUI
import SwiftUI

// The Desk on the phone and iPad: a board of what's to do, working, needing you, ready to mark
// complete, and done. plans/front-desk.md, plans/desk-board.md
// Tasks linked to threads (plans/work-threads.md): Working, Ready and Done are tasks by their
// thread's state; Needs you marks threads that aren't tasks (Make this a task); To do cards Link
// a thread; task cards Unlink from their menu.

/// The board's columns, left to right: To do, Working, Ready, Waiting for response, Done.
enum MobileDeskColumn: String, CaseIterable, Identifiable {
    case todo, working, ready, waiting, done
    var id: String { rawValue }

    var title: String {
        switch self {
        case .todo: "To do"
        case .working: "Working"
        case .ready: "Ready"
        case .waiting: "Waiting for response"
        case .done: "Done"
        }
    }
    /// On the phone's tabs.
    var short: String {
        switch self {
        case .todo: "To do"
        case .working: "Working"
        case .ready: "Ready"
        case .waiting: "Waiting"
        case .done: "Done"
        }
    }
    /// A column with nothing in it: one quiet line.
    var empty: String {
        switch self {
        case .todo: "Nothing waiting to start."
        case .working: "Nothing actively running."
        case .ready: "Nothing ready to review."
        case .waiting: "Nothing waiting for a response."
        case .done: "Nothing completed this week."
        }
    }
}

/// The home's first tab: the Desk as a board. To do: requests waiting to be placed (start where
/// the Desk proposes, or choose another place). Working: sessions mid-reply. Needs you: approve
/// or deny in place, open, or swipe left (or long-press) to silence. Review:
/// sessions that finished and ask nothing; swipe left (or Mark Complete) archives one into Done,
/// where Reopen brings it back. The Desk never does work itself: starting a request (a step to
/// pick the model, or a session already there to continue) runs it in its Studio or project in
/// the background, with a note to open it. On a phone, one column at a time under tabs with
/// counts; wide (an iPad, an open iPhone Duo), the columns side by side, scrolling sideways.
struct MobileDeskView: View {
    var initialFilter: Companion.DeskTagFilter = .all
    var onBack: (() -> Void)? = nil
    /// True when shown inside ChatListView's split-view detail pane (already inside a NavigationStack).
    var embedded = false
    /// Optional host-aware chat opener (used by inline split-view Desk to open directly on the chat's owner Mac).
    var onOpenChat: ((UUID, MobileStore) -> Void)? = nil
    @Environment(MobileStore.self) private var store
    @Environment(\.scenePhase) private var scenePhase
    private var isAppActive: Bool {
        MobileAppState.shared.isActive || (!MobileAppState.shared.isBackground && scenePhase == .active)
    }
    private struct GoalDraft: Identifiable {
        let id: UUID
        let title: String
        let goal: String
    }

    @State private var ask = ""
    @State private var askGoal = ""
    @State private var showingAskGoal = false
    @State private var askPlace: Companion.DeskPlace?
    @State private var pickingAskPlace = false
    @State private var tagFilter: Companion.DeskTagFilter

    init(initialFilter: Companion.DeskTagFilter = .all, onBack: (() -> Void)? = nil, embedded: Bool = false, onOpenChat: ((UUID, MobileStore) -> Void)? = nil) {
        self.initialFilter = initialFilter
        self.onBack = onBack
        self.embedded = embedded
        self.onOpenChat = onOpenChat
        _tagFilter = State(initialValue: initialFilter)
    }
    @State private var cachedPlaces: [Companion.DeskPlace] = []
    @State private var retaggingHeld: Companion.DeskHeld?
    @State private var editingGoal: GoalDraft?
    @State private var adding = false
    @FocusState private var asking: Bool
    /// Waiting items and requests acted on here, hidden until the Desk stops listing them.
    @State private var settled = Set<UUID>()
    /// Waiting things being silenced (silenceKey), hidden until the Mac answers.
    @State private var silencing = Set<String>()
    /// Silenced things being put back (silenceKey), off the silenced list until the Mac answers.
    @State private var unsilencing = Set<String>()
    /// The last thing silenced here: a few seconds to Undo it.
    @State private var silencedNote: Companion.DeskWaiting?
    /// Sessions being marked complete, reopened, or dismissed from Done here, hidden until the Mac answers.
    @State private var completing = Set<UUID>()
    @State private var reopening = Set<UUID>()
    @State private var dismissingDone = Set<UUID>()
    /// The Desk's width: the columns side by side when there's room.
    @State private var width: CGFloat = 0
    /// The phone's column; nil until the Desk first answers (then Needs you if anything does).
    @State private var column: MobileDeskColumn?
    /// Wide, the board has been scrolled to Needs you once.
    @State private var showedNeedsYou = false
    @State private var busy = Set<UUID>()
    /// Places picked from the place chip, per request; Start uses them.
    @State private var chosen: [UUID: Companion.DeskPlace] = [:]
    @State private var choosing: Companion.DeskRequest?
    /// Start was tapped with no place: once one is picked, its step opens.
    @State private var startAfterChoosing: Companion.DeskRequest?
    /// The request in Start's step (MobileDeskStartSheet).
    @State private var starting: Companion.DeskRequest?
    /// The request whose Link a thread sheet is open.
    @State private var linking: Companion.DeskRequest?
    /// Why the Desk couldn't be read, shown until it can.
    @State private var loadProblem: String?
    /// An action that didn't go through.
    @State private var actionProblem: String?
    /// The last request started (or continued) from here: it runs in the background, with a note to open it.
    @State private var started: (name: String, chat: UUID, continued: Bool)?
    @State private var showingAutomations = false
    @State private var showingAgents = false
    @State private var creatingAgentForPlace: Companion.DeskPlace?
    @State private var runningAgents: Set<UUID> = []
    /// A run's session picked in Automations: opened once the sheet has closed.
    @State private var automationPick: UUID?
    private struct DeskScrollTarget: Equatable {
        let token: UUID
        let column: MobileDeskColumn
        let cardID: UUID
    }

    @State private var highlightedCardID: UUID?
    @State private var highlightClearTask: Task<Void, Never>?
    @State private var scrollTarget: DeskScrollTarget?
    @State private var checkingSources = false

    /// What the Desk's tab counts, as of its last answer: what needs you and requests
    /// waiting to be placed (not what's ready to mark complete: nothing waits on that).
    static func waiting(_ desk: Companion.Desk) -> Int { desk.needsYou.count + desk.incoming.count }

    /// Wider than this, the columns go side by side.
    static let boardWidth: CGFloat = 560
    static func isWide(_ width: CGFloat) -> Bool { width - 32 > boardWidth }
    /// A column's width, side by side.
    static let columnWidth: CGFloat = 320

    /// What silencing hides: the item, or for a reply (its id is the session's) the question it asks.
    static func silenceKey(_ item: Companion.DeskWaiting) -> String {
        "\(item.chatID.uuidString)|\(item.id.uuidString)|\(item.kind == "reply" ? item.text : "")"
    }
    static func silenceKey(_ item: Companion.DeskReady) -> String { "ready|\(item.id.uuidString)|\(item.text)" }

    /// "6 min. ago", short enough for a card's top line beside its place in a column.
    static func ago(_ date: Date) -> String {
        Date().timeIntervalSince(date) < 60 ? "just now" : date.formatted(.relative(presentation: .numeric, unitsStyle: .abbreviated))
    }

    private var desk: Companion.Desk? { store.latestDesk }
    private var allNeedsYou: [Companion.DeskWaiting] {
        (desk?.needsYou ?? []).filter { !settled.contains($0.id) && !silencing.contains(Self.silenceKey($0)) }
    }
    private var allIncoming: [Companion.DeskRequest] { (desk?.incoming ?? []).filter { !settled.contains($0.id) } }
    private var allWorking: [Companion.DeskWorking] { desk?.working ?? [] }
    private var allReady: [Companion.DeskReady] {
        (desk?.ready ?? []).filter { !completing.contains($0.id) && !silencing.contains(Self.silenceKey($0)) }
    }
    private var allHeld: [Companion.DeskHeld] { desk?.onHold ?? [] }
    private var supportsHold: Bool { desk?.onHold != nil }
    private var columns: [MobileDeskColumn] { MobileDeskColumn.allCases.filter { $0 != .waiting || supportsHold } }
    private var allDone: [Companion.DeskDone] {
        (desk?.done ?? []).filter { !reopening.contains($0.id) && !dismissingDone.contains($0.id) }
    }
    /// Silenced, still waiting in their sessions: the quiet row at the foot of Needs you.
    private var allSilenced: [Companion.DeskWaiting] { (desk?.silenced ?? []).filter { !unsilencing.contains(Self.silenceKey($0)) } }

    private var needsYou: [Companion.DeskWaiting] {
        tagFilter == .all ? allNeedsYou : allNeedsYou.filter { tagFilter.matches($0.place) }
    }
    private var incoming: [Companion.DeskRequest] {
        tagFilter == .all ? allIncoming : allIncoming.filter { tagFilter.matches(place(for: $0)) }
    }
    private var working: [Companion.DeskWorking] {
        tagFilter == .all ? allWorking : allWorking.filter { tagFilter.matches($0.place) }
    }
    private var ready: [Companion.DeskReady] {
        tagFilter == .all ? allReady : allReady.filter { tagFilter.matches($0.place) }
    }
    private var held: [Companion.DeskHeld] {
        tagFilter == .all ? allHeld : allHeld.filter { tagFilter.matches($0.place) }
    }
    private var done: [Companion.DeskDone] {
        tagFilter == .all ? allDone : allDone.filter { tagFilter.matches($0.place) }
    }
    private var silenced: [Companion.DeskWaiting] {
        tagFilter == .all ? allSilenced : allSilenced.filter { tagFilter.matches($0.place) }
    }

    private struct TagSummary: Identifiable, Hashable {
        var id: String { name.lowercased() }
        var name: String
        var kind: String?
        var openCount: Int
        var totalCount: Int
    }

    private var tagSummaries: (tags: [TagSummary], untaggedOpen: Int, untaggedTotal: Int, totalOpen: Int) {
        var kindsByKey: [String: (name: String, kind: String)] = [:]
        for place in cachedPlaces where place.kind != "loose" {
            kindsByKey[place.name.lowercased()] = (place.name, place.kind)
        }
        for group in store.chatList?.groups ?? [] {
            if group.kind == .studio {
                kindsByKey[group.title.lowercased()] = (group.title, "studio")
            } else if group.kind == .projects {
                for chat in group.chats {
                    if let project = chat.project, !project.isEmpty {
                        kindsByKey[project.lowercased()] = (project, "project")
                    }
                }
            }
        }
        var openCounts: [String: Int] = [:]
        var totalCounts: [String: Int] = [:]
        var names: [String: String] = [:]
        var untaggedOpen = 0
        var untaggedTotal = 0
        var totalOpen = 0

        func record(_ raw: String?, kind: String? = nil, isOpen: Bool) {
            if isOpen { totalOpen += 1 }
            guard let tag = Companion.DeskTagFilter.tag(for: raw) else {
                if isOpen { untaggedOpen += 1 }
                untaggedTotal += 1
                return
            }
            let key = tag.lowercased()
            if names[key] == nil { names[key] = kindsByKey[key]?.name ?? tag }
            if let kind, kind != "loose", kindsByKey[key] == nil { kindsByKey[key] = (tag, kind) }
            if isOpen { openCounts[key, default: 0] += 1 }
            totalCounts[key, default: 0] += 1
        }

        for req in allIncoming {
            let p = place(for: req)
            record(Companion.DeskTagFilter.tag(for: p), kind: p?.kind, isOpen: true)
        }
        for item in allWorking { record(item.place, isOpen: true) }
        for item in allNeedsYou { record(item.place, isOpen: true) }
        for item in allReady { record(item.place, isOpen: true) }
        for item in allHeld { record(item.place, isOpen: true) }
        for item in allDone { record(item.place, isOpen: false) }

        let tags = totalCounts.keys.map { key in
            TagSummary(
                name: names[key] ?? key,
                kind: kindsByKey[key]?.kind,
                openCount: openCounts[key] ?? 0,
                totalCount: totalCounts[key] ?? 0
            )
        }
        .sorted { lhs, rhs in
            if lhs.openCount != rhs.openCount { return lhs.openCount > rhs.openCount }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
        return (tags, untaggedOpen, untaggedTotal, totalOpen)
    }

    private var effectiveAskPlace: Companion.DeskPlace? {
        if let askPlace { return askPlace }
        if case .place(let name) = tagFilter {
            return cachedPlaces.first { $0.kind != "loose" && $0.name.caseInsensitiveCompare(name) == .orderedSame }
                ?? Companion.DeskPlace(kind: "studio", id: nil, name: name, detail: nil)
        }
        return nil
    }

    private var workingNeedsYou: [Companion.DeskWaiting] { needsYou.filter { $0.kind != "reply" } }
    private var readyNeedsYou: [Companion.DeskWaiting] { needsYou.filter { $0.kind == "reply" } }

    private func isUrgent(_ column: MobileDeskColumn) -> Bool {
        (column == .working && !workingNeedsYou.isEmpty) || (column == .ready && !readyNeedsYou.isEmpty)
    }

    private func count(_ column: MobileDeskColumn) -> Int {
        switch column {
        case .todo: incoming.count
        case .working: workingNeedsYou.count + working.count
        case .ready: readyNeedsYou.count + ready.count
        case .waiting: held.count
        case .done: done.count
        }
    }

    private var wide: Bool { Self.isWide(width) }
    private var shown: MobileDeskColumn {
        column ?? (!readyNeedsYou.isEmpty ? .ready : !workingNeedsYou.isEmpty ? .working : !ready.isEmpty ? .ready : .todo)
    }

    private var deskContent: some View {
        Group {
            if wide { board } else { tabbed }
        }
        // Each scope on the Desk in its own color, on its cards and filter chips (DeskScopeColor).
        .environment(\.deskScopeColors, DeskScopeColor.assign(tagSummaries.tags.map(\.name)))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle("Desk")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: initialFilter) { _, next in tagFilter = next }
        .onChange(of: store.activeDeskReveal?.token, initial: true) { _, _ in
            guard let request = store.activeDeskReveal else { return }
            Task { @MainActor in await handleDeskReveal(request) }
        }
        .modifier(WideListHeader(on: !embedded) {
            HStack(spacing: 0) {
                if let onBack {
                    Button(action: onBack) {
                        Image(systemName: "chevron.left").font(.body.weight(.semibold))
                            .frame(width: 44, height: 44, alignment: .leading).contentShape(Rectangle())
                    }
                    .accessibilityLabel("Back to Agents")
                    .accessibilityIdentifier("desk-back-to-agents")
                }
                Text("Desk").font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                MobileThreadSearchButton { open($0.id) }
            }
        })
    }

    var body: some View {
        Group {
            if embedded {
                deskContent
            } else {
                NavigationStack { deskContent }
            }
        }
        .onChange(of: store.dismissSheetsToken) {
            showingAutomations = false
            showingAgents = false
            creatingAgentForPlace = nil
            choosing = nil
            pickingAskPlace = false
            retaggingHeld = nil
            editingGoal = nil
            linking = nil
            starting = nil
        }
        .sheet(isPresented: $showingAgents) {
            MobileDeskAgentsSheet(
                agents: desk?.agents ?? [],
                places: cachedPlaces,
                runningIDs: runningAgents,
                onRun: { id in runAgent(id) },
                onOpenChat: { sessionID in
                    showingAgents = false
                    open(sessionID)
                },
                onError: { actionProblem = $0 }
            )
            .environment(store)
        }
        .sheet(item: $creatingAgentForPlace) { place in
            MobileDeskAgentEditorSheet(existing: nil, initialPlace: place, places: cachedPlaces) { actionProblem = $0 }
                .environment(store)
        }
        .sheet(isPresented: $showingAutomations, onDismiss: {
            if let id = automationPick { automationPick = nil; open(id) }
        }) { MobileAutomationsView { automationPick = $0 }.environment(store) }
        .sheet(item: $choosing, onDismiss: {
            if let request = startAfterChoosing { startAfterChoosing = nil; if place(for: request) != nil { start(request) } }
        }) { request in
            MobileDeskPlacePicker(current: place(for: request)) { picked in
                chosen[request.id] = picked
                Task { _ = try? await store.setDeskPlace(request.id, place: picked) }
            }
            .environment(store)
        }
        .sheet(isPresented: $pickingAskPlace) {
            MobileDeskPlacePicker(current: effectiveAskPlace, allowAuto: true, includeLoose: false, onAuto: {
                askPlace = nil
            }) { picked in
                askPlace = picked
            }
            .environment(store)
        }
        .sheet(item: $retaggingHeld) { item in
            let current = item.place.flatMap { name in
                cachedPlaces.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
            }
            MobileDeskPlacePicker(current: current, includeLoose: false) { picked in
                Task {
                    do { _ = try await store.setDeskPlace(item.id, place: picked) }
                    catch { actionProblem = Self.describe(error) }
                }
            }
            .environment(store)
        }
        .sheet(item: $editingGoal) { draft in
            MobileDeskGoalSheet(title: draft.title, initial: draft.goal) { updated in
                Task {
                    do { _ = try await store.setDeskGoal(draft.id, goal: updated) }
                    catch { actionProblem = Self.describe(error) }
                }
            }
        }
        .sheet(item: $linking) { request in
            if let place = place(for: request) {
                MobileDeskLinkSheet(request: request, place: place) { actionProblem = $0 }
                    .environment(store)
            }
        }
        .sheet(item: $starting) { request in
            if let place = place(for: request) {
                MobileDeskStartSheet(request: request, place: place, placeChanged: chosen[request.id] != nil, changed: { picked in
                    chosen[request.id] = picked
                    Task { _ = try? await store.setDeskPlace(request.id, place: picked) }
                }) { body, name in
                    begin(request, body, name: name)
                }
                .environment(store)
            }
        }
        .overlay(alignment: .bottom) {
            VStack(spacing: 8) {
                // Silenced: a few seconds to take it back.
                if let note = silencedNote {
                    HStack(spacing: 10) {
                        Image(systemName: "bell.slash.fill").foregroundStyle(.indigo)
                        Text("Silenced \(deskContext(title: note.title, place: note.place, subtitle: note.subtitle))").font(.subheadline.weight(.medium)).lineLimit(1)
                        Spacer(minLength: 4)
                        Button("Undo") { unsilence(note) }.font(.subheadline.weight(.semibold))
                            .accessibilityIdentifier("desk-undo-silence")
                    }
                    .padding(.horizontal, 16).padding(.vertical, 12)
                    .background(.regularMaterial, in: Capsule())
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("desk-silenced-note")
                    .task(id: Self.silenceKey(note)) {
                        try? await Task.sleep(for: .seconds(6))
                        withAnimation { if silencedNote.map(Self.silenceKey) == Self.silenceKey(note) { silencedNote = nil } }
                    }
                }
                if let started {
                    HStack(spacing: 10) {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                        Text("\(started.continued ? "Continued" : "Started") in \(started.name)").font(.subheadline.weight(.medium)).lineLimit(1)
                        Spacer(minLength: 4)
                        Button("Open") { open(started.chat); self.started = nil }.font(.subheadline.weight(.semibold))
                    }
                    .padding(.horizontal, 16).padding(.vertical, 12)
                    .background(.regularMaterial, in: Capsule())
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("desk-started")
                    .task(id: started.chat) {
                        try? await Task.sleep(for: .seconds(5))
                        withAnimation { self.started = nil }
                    }
                }
            }
            .padding(.horizontal, 16).padding(.bottom, 12)
        }
        .alert("Couldn't update the Desk", isPresented: Binding(get: { actionProblem != nil }, set: { if !$0 { actionProblem = nil } })) {
            Button("OK", role: .cancel) { actionProblem = nil }
        } message: { Text(actionProblem ?? "") }
        // The phone opens on Ready or Working when something there needs you, else To do; then stays where it's put.
        .onChange(of: desk != nil, initial: true) { _, loaded in
            if loaded, column == nil {
                column = !readyNeedsYou.isEmpty ? .ready : !workingNeedsYou.isEmpty ? .working : !ready.isEmpty ? .ready : .todo
            }
        }
        // On screen: kept current, like the chat list.
        .task(id: isAppActive) {
            guard isAppActive else { return }
            while !Task.isCancelled {
                await refresh()
                try? await Task.sleep(for: .seconds(4))
            }
        }
    }

    // MARK: Layouts

    /// What's above the board: a problem reaching the Mac, the ask box with Check for updates, or that it's loading.
    @ViewBuilder private var top: some View {
        if let problem = store.problem ?? loadProblem {
            MobileProblemCard(problem, updated: store.chatsUpdatedAt) { await refresh() }
        }
        // Nothing to ask of a Mac without the Desk, or one not reached yet.
        if desk != nil || (loadProblem == nil && store.problem == nil) {
            HStack(alignment: .bottom, spacing: 8) {
                askBox
                if let desk { checkSourcesButton(desk) }
            }
            let tagsInfo = tagSummaries
            if !tagsInfo.tags.isEmpty || tagsInfo.untaggedTotal > 0 || tagFilter != .all {
                filterBar(tagsInfo)
            }
            if case .place(let activeName) = tagFilter {
                filteredAgentStrip(for: activeName)
            }
            if let watch = desk?.watch { watchLine(watch) }
        }
        if desk == nil, loadProblem == nil, store.problem == nil { loading }
    }

    /// The always-on Desk's status line (plans/always-on-desk.md): what it watches and when it
    /// last looked, a source's problem in orange, then today's count and the next digest.
    @ViewBuilder
    private func filteredAgentStrip(for placeName: String) -> some View {
        let matchedPlace = cachedPlaces.first { $0.kind != "loose" && $0.name.caseInsensitiveCompare(placeName) == .orderedSame }
        let matched = (desk?.agents ?? []).first { agent in
            agent.matchesPlaceName(placeName, placeID: matchedPlace?.id)
        }
        if let agent = matched {
            let running = agent.isRunning == true || runningAgents.contains(agent.id)
            HStack(spacing: 8) {
                MobileAgentAvatar(agent: agent, size: 30)
                VStack(alignment: .leading, spacing: 1) {
                    Text(agent.name).font(.footnote.weight(.semibold)).lineLimit(1)
                    if let checked = agent.lastCheckedAt {
                        Text("Checked \(Self.ago(checked))" + (agent.lastSummary.map { " · \($0)" } ?? ""))
                            .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                    } else {
                        Text("\(agent.automationCount ?? 0) automation\((agent.automationCount ?? 0) == 1 ? "" : "s")")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 4)
                Button { runAgent(agent.id) } label: {
                    if running { ProgressView().controlSize(.mini) }
                    else { Image(systemName: "arrow.clockwise") }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(running)
                .accessibilityLabel("Check now")
                Button("Chat") { open(agent.sessionID) }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(uiColor: .secondarySystemGroupedBackground)))
        } else {
            Button {
                creatingAgentForPlace = matchedPlace ?? Companion.DeskPlace(kind: "studio", id: nil, name: placeName, detail: nil)
            } label: {
                Label("Add an Agent for \(placeName)…", systemImage: "person.badge.plus")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 4)
        }
    }

    private func runAgent(_ id: UUID) {
        guard !runningAgents.contains(id) else { return }
        runningAgents.insert(id)
        Task { @MainActor in
            defer { runningAgents.remove(id) }
            do { _ = try await store.runDeskAgent(id) }
            catch { actionProblem = Self.describe(error) }
        }
    }

    private func watchLine(_ watch: Companion.DeskWatch) -> some View {
        let problem = watch.sources.first { $0.problem != nil }
        let checked = watch.sources.compactMap(\.lastChecked).max()
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Circle().fill(problem == nil ? Color.green : Color.orange).frame(width: 7, height: 7)
                Text("Watching " + watch.sources.map(\.name).joined(separator: " · ")
                     + (checked.map { " · checked " + $0.formatted(.relative(presentation: .named)) } ?? ""))
                    .lineLimit(1)
            }
            .font(.footnote.weight(.medium))
            if let problem {
                Text("\(problem.name): \(problem.problem ?? "")").font(.caption).foregroundStyle(.orange).lineLimit(2)
            }
            Text(Self.watchDetail(watch)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
        .padding(.horizontal, 4)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("desk-watch")
    }

    static func watchDetail(_ watch: Companion.DeskWatch) -> String {
        var extra: [String] = []
        if watch.running || watch.pending > 0 { extra.append(watch.running ? "Updating the Desk…" : "\(watch.pending) waiting") }
        extra.append("\(watch.changesToday) change\(watch.changesToday == 1 ? "" : "s") today")
        if let next = watch.nextDigest {
            extra.append("digest " + (Calendar.current.isDateInToday(next) ? next.formatted(date: .omitted, time: .shortened)
                                       : next.formatted(.dateTime.weekday(.abbreviated).hour().minute())))
        }
        return extra.joined(separator: " · ")
    }

    private func checkSourcesButton(_ desk: Companion.Desk) -> some View {
        let running = checkingSources || desk.sourcePull?.isRunning == true
        return Button {
            guard !checkingSources else { return }
            checkingSources = true
            Task { @MainActor in
                defer { checkingSources = false }
                do { try await store.checkDeskSources() }
                catch { actionProblem = Self.describe(error) }
            }
        } label: {
            HStack(spacing: 6) {
                if running { ProgressView().controlSize(.small) }
                else { Image(systemName: "arrow.clockwise").font(.subheadline.weight(.semibold)) }
                if wide {
                    Text(running ? "Checking…" : "Check for updates")
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                }
            }
            .foregroundStyle(running ? Color.secondary : Color.accentColor)
            .padding(.horizontal, wide ? 14 : 0)
            .frame(minWidth: 40, minHeight: 40)
            .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Color(uiColor: .secondarySystemGroupedBackground)))
            .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 1))
            .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(running)
        .accessibilityLabel(running ? "Checking for updates" : "Check for updates")
        .accessibilityIdentifier("desk-check-sources")
    }

    /// A phone: the ask box, then the column tabs (they stay at the top as the cards scroll),
    /// then one column's cards.
    private var tabbed: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                    VStack(alignment: .leading, spacing: 8) { top }
                        .padding(.top, 4)
                        .padding(.bottom, 2)
                    Section {
                        VStack(alignment: .leading, spacing: 10) { cards(shown) }
                            .padding(.top, 4)
                            .animation(.easeOut(duration: 0.2), value: ids(shown))
                    } header: {
                        tabs
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 24)
                .frame(maxWidth: 760, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
            .refreshable { await refresh() }
            .onChange(of: scrollTarget, initial: true) { _, target in
                guard let target else { return }
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(120))
                    withAnimation(.easeInOut(duration: 0.3)) {
                        proxy.scrollTo(target.cardID, anchor: .center)
                    }
                }
            }
        }
    }

    /// The columns as tabs, each with its count; the one shown is raised.
    private var tabs: some View {
        Group {
            if supportsHold {
                ScrollViewReader { proxy in
                    ScrollView(.horizontal) { tabButtons }.scrollIndicators(.hidden)
                        .onChange(of: shown, initial: true) { _, column in
                            withAnimation { proxy.scrollTo(column.id, anchor: .center) }
                        }
                }
            } else { tabButtons }
        }
    }

    private var tabButtons: some View {
        HStack(spacing: 2) {
            ForEach(columns) { column in
                let on = shown == column
                let count = count(column)
                Button { withAnimation(.snappy(duration: 0.2)) { self.column = column } } label: {
                    VStack(spacing: 1) {
                        Text("\(count)").font(.headline.monospacedDigit())
                            .foregroundStyle(isUrgent(column) ? Color.attention : on ? Color.primary : Color.metadata)
                        Text(column.short).font(.caption2.weight(on ? .semibold : .medium)).lineLimit(1).minimumScaleFactor(0.8)
                            .foregroundStyle(on ? Color.primary : Color.metadata)
                    }
                    .frame(minWidth: supportsHold ? 56 : 0, maxWidth: .infinity)
                    .padding(.vertical, 6)
                    .background {
                        if on {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(Color(uiColor: .systemGray4))
                                .shadow(color: .black.opacity(0.18), radius: 2, y: 1)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(column.title), \(count)")
                .accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
                .accessibilityIdentifier("desk-tab-\(column.id)")
                .id(column.id)
            }
        }
        .padding(3)
        .background(RoundedRectangle(cornerRadius: 13, style: .continuous).fill(Color(uiColor: .tertiarySystemFill)))
        .padding(.vertical, 6)
        .background(Color(uiColor: .systemGroupedBackground))
    }

    /// Wide: the ask box, then the columns side by side, each scrolling on its own, the board
    /// sideways when they don't all fit (shown at Needs you when something does).
    private var board: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 8) { top }
                .padding(.horizontal, 20)
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    HStack(alignment: .top, spacing: 12) {
                        ForEach(columns) { column in
                            lane(column).id(column)
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.bottom, 12)
                    .frame(maxHeight: .infinity, alignment: .top)
                }
                .scrollIndicators(.hidden)
                .onChange(of: needsYou.isEmpty, initial: true) { _, empty in
                    guard !empty, !showedNeedsYou, scrollTarget == nil else { return }
                    showedNeedsYou = true
                    proxy.scrollTo(!readyNeedsYou.isEmpty ? MobileDeskColumn.ready : MobileDeskColumn.working, anchor: .center)
                }
                .onChange(of: scrollTarget, initial: true) { _, target in
                    guard let target else { return }
                    showedNeedsYou = true
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(80))
                        withAnimation(.easeInOut(duration: 0.3)) {
                            proxy.scrollTo(target.column, anchor: .center)
                        }
                    }
                }
            }
        }
        .padding(.top, 4)
    }

    /// One column, side by side with the others: its name and count, then its cards.
    private func lane(_ column: MobileDeskColumn) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(column.title).font(.subheadline.weight(.semibold))
                Text("\(count(column))").font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(isUrgent(column) ? Color(uiColor: .systemBackground) : Color.metadata)
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .background(Capsule().fill(isUrgent(column) ? Color.attention : Color.primary.opacity(0.08)))
                Spacer(minLength: 0)
                if column == .done, !done.isEmpty {
                    Button("Clear", action: clearDone)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.metadata)
                        .accessibilityLabel("Clear Done")
                        .accessibilityIdentifier("desk-clear-done")
                }
            }
            .padding(.horizontal, 14).padding(.top, 12).padding(.bottom, 10)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(column.title), \(count(column))")
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("desk-section-\(column.id)")
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) { cards(column) }
                        .padding(.horizontal, 10).padding(.bottom, 12)
                        .animation(.easeOut(duration: 0.2), value: ids(column))
                }
                .refreshable { await refresh() }
                .onChange(of: scrollTarget, initial: true) { _, target in
                    guard let target, target.column == column else { return }
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(120))
                        withAnimation(.easeInOut(duration: 0.3)) {
                            proxy.scrollTo(target.cardID, anchor: .center)
                        }
                    }
                }
            }
        }
        .frame(width: Self.columnWidth)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Color.primary.opacity(0.04)))
    }

    // MARK: Reveal & Highlight

    private func cardLocation(for chatID: UUID) -> (column: MobileDeskColumn, cardID: UUID)? {
        if let item = workingNeedsYou.first(where: { $0.chatID == chatID }) { return (.working, item.id) }
        if let item = working.first(where: { $0.id == chatID }) { return (.working, item.id) }
        if let item = readyNeedsYou.first(where: { $0.chatID == chatID }) { return (.ready, item.id) }
        if let item = ready.first(where: { $0.id == chatID }) { return (.ready, item.id) }
        if let item = held.first(where: { $0.chatID == chatID }) { return (.waiting, item.id) }
        if let item = done.first(where: { $0.id == chatID }) { return (.done, item.id) }
        return nil
    }

    private func handleDeskReveal(_ request: MobileHosts.DeskRevealRequest) async {
        tagFilter = .all
        var match = cardLocation(for: request.chatID)
        if match == nil {
            await refresh()
            match = cardLocation(for: request.chatID)
        }
        guard let (targetColumn, cardID) = match else {
            store.clearDeskReveal(request.token)
            return
        }
        withAnimation(.snappy(duration: 0.22)) {
            column = targetColumn
        }
        scrollTarget = DeskScrollTarget(token: request.token, column: targetColumn, cardID: cardID)
        highlightClearTask?.cancel()
        withAnimation(.spring(response: 0.32, dampingFraction: 0.72)) {
            highlightedCardID = cardID
        }
        highlightClearTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(3.5))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.65)) {
                if highlightedCardID == cardID { highlightedCardID = nil }
            }
        }
        store.clearDeskReveal(request.token)
    }

    private func highlightCard<V: View>(_ content: V, id: UUID) -> some View {
        let active = highlightedCardID == id
        return content
            .id(id)
            .overlay {
                if active {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(Color.blue.opacity(0.16))
                        .overlay(
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .strokeBorder(Color.blue, lineWidth: 2.5)
                        )
                        .allowsHitTesting(false)
                        .accessibilityIdentifier("desk-highlighted-card")
                }
            }
            .shadow(color: active ? Color.blue.opacity(0.42) : .clear, radius: active ? 12 : 0, y: 2)
            .scaleEffect(active ? 1.015 : 1.0)
            .animation(.spring(response: 0.32, dampingFraction: 0.72), value: active)
    }

    // MARK: Cards

    @ViewBuilder private func cards(_ column: MobileDeskColumn) -> some View {
        if desk != nil, count(column) == 0 {
            empty(column)
        }
        switch column {
        case .todo:
            ForEach(incoming) { request in
                DeskRequestCard(request: request, place: place(for: request), changed: chosen[request.id] != nil,
                                busy: busy.contains(request.id), swipes: !wide,
                                start: { start(request) },
                                change: { choosing = request },
                                ignore: { ignore(request) },
                                markDone: { markDone(request) },
                                link: hasTasks && place(for: request) != nil ? { linking = request } : nil,
                                writeBack: { writeBack(request.id) },
                                sync: { syncTask(request.id) },
                                editGoal: { editingGoal = GoalDraft(id: request.id, title: request.text, goal: request.goal ?? "") },
                                hold: supportsHold ? { setHold(request.id) } : nil,
                                wait: supportsHold ? { setHold(request.id, waiting: true) } : nil)
            }
        case .working:
            ForEach(workingNeedsYou) { item in
                highlightCard(
                    DeskWaitingCard(item: item, busy: busy.contains(item.id) || busy.contains(item.task ?? item.chatID), swipes: !wide,
                                    open: { open(item.chatID) },
                                    decide: { decide($0, item) },
                                    silence: { silence(item) },
                                    hasTasks: hasTasks,
                                    makeTask: { makeTask(item.chatID) },
                                    unlink: item.task.map { task in { unlink(task) } },
                                    writeBack: item.task.map { task in { writeBack(task) } },
                                    sync: { syncTask(item.task ?? item.chatID) },
                                    completeChat: { completeChat(item.chatID) },
                                    editGoal: item.task.map { task in { editingGoal = GoalDraft(id: task, title: item.taskText ?? item.title, goal: item.goal ?? "") } },
                                    hold: supportsHold ? item.task.map { task in { setHold(task) } } : nil,
                                    wait: supportsHold ? item.task.map { task in { setHold(task, waiting: true) } } : nil),
                    id: item.id
                )
            }
            ForEach(working) { item in
                highlightCard(
                    DeskWorkingCard(item: item, open: { open(item.id) }, stale: store.isStale || loadProblem != nil,
                                    unlink: item.task.map { task in { unlink(task) } },
                                    writeBack: item.task.map { task in { writeBack(task) } },
                                    editGoal: item.task.map { task in { editingGoal = GoalDraft(id: task, title: item.taskText ?? item.title, goal: item.goal ?? "") } }),
                    id: item.id
                )
            }
        case .ready:
            ForEach(readyNeedsYou) { item in
                highlightCard(
                    DeskWaitingCard(item: item, busy: busy.contains(item.id) || busy.contains(item.task ?? item.chatID), swipes: !wide,
                                    open: { open(item.chatID) },
                                    decide: { decide($0, item) },
                                    silence: { silence(item) },
                                    hasTasks: hasTasks,
                                    makeTask: { makeTask(item.chatID) },
                                    unlink: item.task.map { task in { unlink(task) } },
                                    writeBack: item.task.map { task in { writeBack(task) } },
                                    sync: { syncTask(item.task ?? item.chatID) },
                                    completeChat: { completeChat(item.chatID) },
                                    editGoal: item.task.map { task in { editingGoal = GoalDraft(id: task, title: item.taskText ?? item.title, goal: item.goal ?? "") } },
                                    hold: supportsHold ? item.task.map { task in { setHold(task) } } : nil,
                                    wait: supportsHold ? item.task.map { task in { setHold(task, waiting: true) } } : nil),
                    id: item.id
                )
            }
            ForEach(ready) { item in
                highlightCard(
                    DeskReadyCard(item: item, busy: busy.contains(item.task ?? item.id), swipes: !wide, open: { open(item.id) }, complete: { complete(item) }, silence: { silence(item) },
                                  unlink: item.task.map { task in { unlink(task) } },
                                  writeBack: item.task.map { task in { writeBack(task) } },
                                  sync: { syncTask(item.task ?? item.id) },
                                  editGoal: item.task.map { task in { editingGoal = GoalDraft(id: task, title: item.taskText ?? item.title, goal: item.goal ?? "") } },
                                  hold: supportsHold ? item.task.map { task in { setHold(task) } } : nil,
                                  wait: supportsHold ? item.task.map { task in { setHold(task, waiting: true) } } : nil),
                    id: item.id
                )
            }
            if !silenced.isEmpty {
                DeskSilencedList(items: silenced, busy: unsilencing) { unsilence($0) }
            }
        case .waiting:
            ForEach(held) { item in
                highlightCard(
                    MobileDeskHeldCard(item: item, busy: busy.contains(item.id),
                        resume: { setHold(item.id, resume: true) },
                        open: item.chatID.map { chat in { open(chat) } },
                        sync: { syncTask(item.id) },
                        setWaiting: supportsHold ? { setHold(item.id, waiting: $0) } : nil,
                        changePlace: item.chatID == nil ? { retaggingHeld = item } : nil,
                        editGoal: { editingGoal = GoalDraft(id: item.id, title: item.text, goal: item.goal ?? "") },
                        markDone: item.chatID.map { chat in { completeChat(chat) } } ?? { markDoneTask(item.id) }),
                    id: item.id
                )
            }
        case .done:
            if !wide, !done.isEmpty {
                HStack {
                    Spacer(minLength: 0)
                    Button("Clear Done", action: clearDone)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(Color.metadata)
                        .accessibilityIdentifier("desk-clear-done")
                }
                .padding(.horizontal, 4)
            }
            ForEach(done) { item in
                highlightCard(
                    DeskDoneCard(item: item, busy: reopening.contains(item.id) || dismissingDone.contains(item.id),
                                 swipes: !wide, reopen: { reopen(item) }, dismiss: { dismissDone(item) },
                                 writeBack: item.task.map { task in { writeBack(task) } }),
                    id: item.id
                )
            }
        }
    }

    private func ids(_ column: MobileDeskColumn) -> [UUID] {
        switch column {
        case .todo: incoming.map(\.id)
        case .working: workingNeedsYou.map(\.id) + working.map(\.id)
        case .ready: readyNeedsYou.map(\.id) + ready.map(\.id)
        case .waiting: held.map(\.id)
        case .done: done.map(\.id)
        }
    }

    /// A column with nothing in it.
    private func empty(_ column: MobileDeskColumn) -> some View {
        Text(tagFilter == .all ? column.empty : "No \(tagFilter.title) tasks here.")
            .font(.subheadline).foregroundStyle(Color.metadata)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 4).padding(.vertical, 10)
            .accessibilityIdentifier("desk-empty-\(column.id)")
    }

    private var loading: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text("Reading the Desk…").font(.footnote).foregroundStyle(Color.metadata)
        }
        .accessibilityElement(children: .combine)
    }

    private var trimmedAsk: String { ask.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Type what needs doing; optionally define our combined goal and tag to a Studio or project.
    private var askBox: some View {
        let selectedPlace = effectiveAskPlace
        let hasGoal = !askGoal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .bottom, spacing: 6) {
                TextField("What needs doing?", text: $ask, axis: .vertical)
                    .lineLimit(1...5)
                    .focused($asking)
                    .padding(.vertical, 6)
                    .accessibilityIdentifier("desk-ask")
                Button {
                    withAnimation(.snappy(duration: 0.18)) { showingAskGoal.toggle() }
                } label: {
                    Image(systemName: "target")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle((showingAskGoal || hasGoal) ? Color.accentColor : Color.secondary)
                        .frame(width: 28, height: 28)
                        .background(Capsule().fill((showingAskGoal || hasGoal) ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.06)))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(adding)
                .padding(.bottom, 2)
                .accessibilityLabel(hasGoal ? "Combined goal set" : "Add combined goal")
                .accessibilityIdentifier("desk-ask-goal-toggle")
                Button { pickingAskPlace = true } label: {
                    HStack(spacing: 4) {
                        Image(systemName: selectedPlace.map(MobileDeskPlaces.icon) ?? "tag")
                            .font(.caption.weight(.semibold))
                        if let selectedPlace {
                            Text(selectedPlace.name)
                                .font(.caption.weight(.medium))
                                .lineLimit(1)
                        }
                    }
                    .foregroundStyle(selectedPlace != nil ? Color.accentColor : Color.secondary)
                    .padding(.horizontal, selectedPlace != nil ? 9 : 8)
                    .frame(height: 28)
                    .background(Capsule().fill(selectedPlace != nil ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.06)))
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(adding)
                .padding(.bottom, 2)
                .accessibilityLabel(selectedPlace.map { "Tag: \($0.name)" } ?? "Tag Studio or project")
                .accessibilityIdentifier("desk-ask-place")
                Button(action: add) {
                    Group {
                        if adding { ProgressView().controlSize(.small) }
                        else { Image(systemName: "arrow.up.circle.fill").font(.title2) }
                    }
                    .frame(width: 32, height: 32)
                }
                .disabled(trimmedAsk.isEmpty || adding)
                .accessibilityLabel("Add to Desk")
                .accessibilityIdentifier("desk-ask-send")
            }
            if showingAskGoal || hasGoal {
                Divider().opacity(0.5)
                HStack(alignment: .center, spacing: 6) {
                    Image(systemName: "target")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                    TextField("Our goal (what does done look like together?)", text: $askGoal, axis: .vertical)
                        .font(.subheadline)
                        .lineLimit(1...3)
                        .disabled(adding)
                        .accessibilityIdentifier("desk-ask-goal")
                    Button {
                        askGoal = ""
                        withAnimation(.snappy(duration: 0.18)) { showingAskGoal = false }
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(Color.metadata)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear goal")
                }
                .padding(.bottom, 4)
            }
        }
        .padding(.leading, 14).padding(.trailing, 6).padding(.vertical, 4)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Color(uiColor: .secondarySystemGroupedBackground)))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
            .strokeBorder(asking ? Color.accentColor.opacity(0.6) : Color.primary.opacity(0.06), lineWidth: asking ? 1.5 : 1))
    }

    private func filterBar(_ info: (tags: [TagSummary], untaggedOpen: Int, untaggedTotal: Int, totalOpen: Int)) -> some View {
        ScrollView(.horizontal) {
            HStack(spacing: 6) {
                filterChip(title: "All", icon: nil, count: info.totalOpen, filter: .all, id: "all")
                let colors = DeskScopeColor.assign(info.tags.map(\.name))
                ForEach(info.tags) { tag in
                    let icon = tag.kind == "studio" ? "paintpalette" : tag.kind == "project" ? "folder" : "tag"
                    filterChip(title: tag.name, icon: icon, count: tag.openCount, filter: .place(tag.name), id: tag.name.lowercased(),
                               tint: DeskScopeColor.color(tag.name, in: colors))
                }
                if case .places(let label, let names) = tagFilter {
                    let count = info.tags.filter { t in names.contains { t.name.caseInsensitiveCompare($0) == .orderedSame } }.reduce(0) { $0 + $1.openCount }
                    filterChip(title: label, icon: "square.stack", count: count, filter: tagFilter, id: "agent:" + label.lowercased())
                }
                if case .place(let activeName) = tagFilter,
                   !info.tags.contains(where: { $0.name.caseInsensitiveCompare(activeName) == .orderedSame }) {
                    filterChip(title: activeName, icon: "tag", count: 0, filter: .place(activeName), id: activeName.lowercased())
                }
                if info.untaggedTotal > 0 || tagFilter == .untagged {
                    filterChip(title: "Untagged", icon: "tag.slash", count: info.untaggedOpen, filter: .untagged, id: "untagged")
                }
            }
            .padding(.vertical, 2)
        }
        .scrollIndicators(.hidden)
        .accessibilityIdentifier("desk-tag-filter-bar")
    }

    /// `tint`: a scope's own color, the same as its tag on the cards.
    private func filterChip(title: String, icon: String?, count: Int, filter: Companion.DeskTagFilter, id: String, tint: Color? = nil) -> some View {
        let selected = tagFilter == filter
        return Button {
            withAnimation(.snappy(duration: 0.18)) {
                tagFilter = (selected && filter != .all) ? .all : filter
                askPlace = nil
            }
        } label: {
            HStack(spacing: 5) {
                if let icon {
                    Image(systemName: icon).font(.caption2.weight(.semibold))
                        .foregroundStyle(selected ? Color.white : tint ?? Color.primary)
                }
                Text(title)
                    .font(.caption.weight(selected ? .semibold : .medium))
                    .lineLimit(1)
                if count > 0 {
                    Text("\(count)")
                        .font(.caption2.weight(.semibold).monospacedDigit())
                        .foregroundStyle(selected ? Color.white.opacity(0.9) : Color.metadata)
                }
            }
            .foregroundStyle(selected ? Color.white : Color.primary)
            .padding(.horizontal, 11).padding(.vertical, 6)
            .background(Capsule().fill(selected ? (tint ?? Color.accentColor) : (tint?.opacity(0.14) ?? Color(uiColor: .secondarySystemGroupedBackground))))
            .overlay(Capsule().strokeBorder(selected ? Color.clear : (tint?.opacity(0.3) ?? Color.primary.opacity(0.08)), lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityLabel(count > 0 ? "\(title), \(count)" : title)
        .accessibilityIdentifier("desk-filter-\(id)")
    }

    // MARK: Actions

    private func refresh() async {
        async let chats: Void = store.loadChats()
        do {
            let fresh = try await store.desk()
            loadProblem = nil
            // What the Desk no longer lists needn't stay hidden.
            settled = settled.filter { id in fresh.needsYou.contains { $0.id == id } || fresh.incoming.contains { $0.id == id } }
            if cachedPlaces.isEmpty, let loaded = try? await store.deskPlaces() {
                cachedPlaces = loaded
            }
        } catch is CancellationError {
        } catch {
            if !Task.isCancelled { loadProblem = Self.describe(error) }
        }
        await chats
    }

    /// Opens a session on whichever paired Mac owns it (e.g. a Studio-hosted agent or a MacBook-hosted work thread).
    private func open(_ chat: UUID) {
        Task {
            var owner = store.hosts?.hostOwning(chatID: chat, preferring: store)
            if owner == nil {
                if let hosts = store.hosts, hosts.paired.count > 1 {
                    await hosts.refreshAll()
                    owner = hosts.hostOwning(chatID: chat, preferring: store)
                } else {
                    await store.loadChats()
                }
            }
            let target = owner ?? store
            if let onOpenChat {
                onOpenChat(chat, target)
            } else {
                if let hosts = store.hosts, target !== hosts.active {
                    hosts.select(target)
                }
                target.pendingChat = chat
                onBack?()
            }
        }
    }

    private func add() {
        let text = trimmedAsk
        guard !text.isEmpty, !adding else { return }
        let selectedPlace = effectiveAskPlace
        let goal = askGoal.trimmingCharacters(in: .whitespacesAndNewlines)
        adding = true
        Task {
            defer { adding = false }
            do {
                _ = try await store.addToDesk(text, place: selectedPlace?.name, placeID: selectedPlace?.id, placeKind: selectedPlace?.kind, goal: goal.isEmpty ? nil : goal)
                ask = ""
                askGoal = ""
                showingAskGoal = false
                asking = false
                // On a phone, the new request shows in To do.
                withAnimation { column = .todo }
            } catch { actionProblem = Self.describe(error) }
        }
    }

    /// Approve or deny in place, with the same call the session's own card makes.
    private func decide(_ decision: String, _ item: Companion.DeskWaiting) {
        guard busy.insert(item.id).inserted else { return }
        Task {
            defer { busy.remove(item.id) }
            do {
                _ = try await store.decide(decision, item: item.id, in: item.chatID)
                settled.insert(item.id)
                _ = try? await store.desk()
            } catch { actionProblem = Self.describe(error) }
        }
    }

    /// Silence: off the Desk on every device, without answering it; it stays waiting in its
    /// session, and something new from it shows again.
    private func silence(_ item: Companion.DeskWaiting) {
        let key = Self.silenceKey(item)
        guard silencing.insert(key).inserted else { return }
        Task {
            defer { silencing.remove(key) }
            do {
                _ = try await store.silenceDesk(item)
                // A few seconds to take it back; it's also listed under "silenced".
                withAnimation { silencedNote = item }
            } catch let error as MobileError where error.status == 404 {
                actionProblem = "Silencing needs the newest Chatterbox on the Mac. Update it there to use it."
            } catch { actionProblem = Self.describe(error) }
        }
    }

    /// Unsilence (Undo, or the silenced list): back on the Desk on every device.
    private func unsilence(_ item: Companion.DeskWaiting) {
        let key = Self.silenceKey(item)
        guard unsilencing.insert(key).inserted else { return }
        if silencedNote.map(Self.silenceKey) == key { withAnimation { silencedNote = nil } }
        Task {
            defer { unsilencing.remove(key) }
            do {
                _ = try await store.unsilenceDesk(item)
                withAnimation { column = item.kind == "reply" ? .ready : .working }
            } catch let error as MobileError where error.status == 404 {
                actionProblem = "Unsilencing needs the newest Chatterbox on the Mac. Update it there to use it."
            } catch { actionProblem = Self.describe(error) }
        }
    }

    /// Silence a session ready to mark complete: off the board until something new happens in it.
    private func silence(_ item: Companion.DeskReady) {
        let key = Self.silenceKey(item)
        guard silencing.insert(key).inserted else { return }
        Task {
            defer { silencing.remove(key) }
            do { _ = try await store.silenceDesk(item) } catch { actionProblem = Self.describe(error) }
        }
    }

    private func setHold(_ task: UUID, resume: Bool = false, waiting: Bool = false) {
        guard supportsHold, busy.insert(task).inserted else { return }
        Task {
            defer { busy.remove(task) }
            do {
                let updated = try await store.holdDesk(task, resume: resume, waiting: waiting)
                if !resume { column = .waiting }
                else if updated.ready?.contains(where: { $0.task == task }) == true
                    || updated.needsYou.contains(where: { $0.task == task && $0.kind == "reply" }) { column = .ready }
                else if updated.working.contains(where: { $0.task == task })
                    || updated.needsYou.contains(where: { $0.task == task }) { column = .working }
                else { column = .todo }
            } catch { actionProblem = Self.describe(error) }
        }
    }

    /// Mark complete: the Mac archives it, and it moves to Done.
    private func complete(_ item: Companion.DeskReady) {
        guard completing.insert(item.id).inserted else { return }
        Task {
            defer { completing.remove(item.id) }
            do {
                _ = try await store.completeDesk(item.id)
            } catch let error as MobileError where error.status == 404 {
                actionProblem = "Mark Complete needs the newest Chatterbox on the Mac. Update it there to use it."
            } catch { actionProblem = Self.describe(error) }
        }
    }

    /// Write-back: the Mac asks an agent to make the change in the task's source; that session opens.
    private func writeBack(_ task: UUID) {
        guard busy.insert(task).inserted else { return }
        Task {
            defer { busy.remove(task) }
            do {
                let detail = try await store.writeBackDesk(task)
                open(detail.summary.id)
            } catch let error as MobileError where error.status == 404 {
                actionProblem = "That needs the newest Chatterbox on the Mac. Update it there to use it."
            } catch { actionProblem = Self.describe(error) }
        }
    }

    /// Sync: asks an agent to check email and ClickUp just for this task; its session opens.
    private func syncTask(_ id: UUID) {
        guard busy.insert(id).inserted else { return }
        Task {
            defer { busy.remove(id) }
            do {
                let detail = try await store.syncDeskTask(id)
                open(detail.summary.id)
            } catch let error as MobileError where error.status == 404 {
                actionProblem = "Sync needs the newest Chatterbox on the Mac. Update it there to use it."
            } catch { actionProblem = Self.describe(error) }
        }
    }

    /// Move to match: its source is finished, so its thread is marked complete.
    private func completeChat(_ chat: UUID) {
        guard completing.insert(chat).inserted else { return }
        Task {
            defer { completing.remove(chat) }
            do { _ = try await store.completeDesk(chat) } catch { actionProblem = Self.describe(error) }
        }
    }

    /// Reopen: unarchived, it leaves Done.
    private func reopen(_ item: Companion.DeskDone) {
        guard reopening.insert(item.id).inserted else { return }
        Task {
            defer { reopening.remove(item.id) }
            do { _ = try await store.reopenDesk(item.id) } catch { actionProblem = Self.describe(error) }
        }
    }

    /// Dismiss from Done: hides the completed card from the Desk while keeping its archived session.
    private func dismissDone(_ item: Companion.DeskDone) {
        guard dismissingDone.insert(item.id).inserted else { return }
        Task {
            defer { dismissingDone.remove(item.id) }
            do { _ = try await store.dismissDeskDone(item.id) }
            catch let error as MobileError where error.status == 404 {
                actionProblem = "Dismissing Done cards needs the newest Chatterbox on the Mac. Update it there to use it."
            } catch { actionProblem = Self.describe(error) }
        }
    }

    /// Clear Done: dismisses the visible Done cards while keeping their archived sessions.
    private func clearDone() {
        let ids = done.map(\.id).filter { !dismissingDone.contains($0) }
        guard !ids.isEmpty else { return }
        dismissingDone.formUnion(ids)
        Task {
            defer { dismissingDone.subtract(ids) }
            do { _ = try await store.clearDeskDone(ids) }
            catch let error as MobileError where error.status == 404 {
                actionProblem = "Clearing Done needs the newest Chatterbox on the Mac. Update it there to use it."
            } catch { actionProblem = Self.describe(error) }
        }
    }

    /// Start: first its step (the place, a session already there to continue, the model); with
    /// no place yet, the places first.
    private func start(_ request: Companion.DeskRequest) {
        guard place(for: request) != nil else { startAfterChoosing = request; choosing = request; return }
        guard !busy.contains(request.id) else { return }
        starting = request
    }

    /// Sends what the start step chose; `name` is where it went, for the note.
    private func begin(_ request: Companion.DeskRequest, _ body: Companion.DeskStartRequest, name: String) {
        guard busy.insert(request.id).inserted else { return }
        Task {
            defer { busy.remove(request.id) }
            do {
                let detail = try await store.startDesk(request.id, body)
                settled.insert(request.id)
                chosen[request.id] = nil
                // It runs in the background; the Desk stays, with a note to open it.
                withAnimation { started = (name, detail.summary.id, body.continueChat != nil) }
                _ = try? await store.desk()
            } catch { actionProblem = Self.describe(error) }
        }
    }

    private func markDone(_ request: Companion.DeskRequest) {
        markDoneTask(request.id)
    }

    private func markDoneTask(_ id: UUID) {
        guard busy.insert(id).inserted else { return }
        Task {
            defer { busy.remove(id) }
            do {
                _ = try await store.markDeskDone(id)
                settled.insert(id)
                chosen[id] = nil
            } catch { actionProblem = Self.describe(error) }
        }
    }

    private func ignore(_ request: Companion.DeskRequest) {
        guard busy.insert(request.id).inserted else { return }
        Task {
            defer { busy.remove(request.id) }
            do {
                _ = try await store.ignoreDesk(request.id)
                settled.insert(request.id)
                chosen[request.id] = nil
            } catch { actionProblem = Self.describe(error) }
        }
    }

    private func place(for request: Companion.DeskRequest) -> Companion.DeskPlace? {
        chosen[request.id] ?? request.proposed
    }

    /// Whether the Mac keeps tasks (an older one sends no `linked`).
    private var hasTasks: Bool { desk?.linked != nil }

    /// Make this a task: the thread goes on the board as a task, already linked.
    private func makeTask(_ chat: UUID) {
        guard busy.insert(chat).inserted else { return }
        Task {
            defer { busy.remove(chat) }
            do { _ = try await store.makeTask(chat) } catch { actionProblem = Self.describe(error) }
        }
    }

    /// Unlink: the task goes back to To do; its thread carries on.
    private func unlink(_ task: UUID) {
        guard busy.insert(task).inserted else { return }
        Task {
            defer { busy.remove(task) }
            do { _ = try await store.unlinkDesk(task); withAnimation { column = .todo } } catch { actionProblem = Self.describe(error) }
        }
    }

    static func describe(_ error: Error) -> String {
        if let error = error as? MobileError, error.status == 404 {
            return "The Desk isn't on this Mac yet. Update Chatterbox on the Mac to use it."
        }
        return error.localizedDescription
    }
}

// MARK: - Places

enum MobileDeskPlaces {
    static func icon(_ place: Companion.DeskPlace?) -> String {
        switch place?.kind {
        case "studio": "paintpalette"
        case "project": "star.square.fill"
        case "loose": "bubble.left"
        case nil: "questionmark.circle"
        default: "tray"
        }
    }

    /// The same place, whether or not each copy carries its detail line.
    static func same(_ a: Companion.DeskPlace?, _ b: Companion.DeskPlace) -> Bool {
        guard let a else { return false }
        return a.kind == b.kind && a.id == b.id && (a.id != nil || a.name == b.name)
    }
}

/// A Studio or project's name, small, with its kind's symbol.

struct DeskPlaceTag: View {
    let name: String
    var body: some View { DeskScopeTag(name: name) }
}

/// A card's surface: the grouped background's raised fill, with a hairline (or `stroke`).
extension View {
    func deskCard(stroke: Color = Color.primary.opacity(0.06), width: CGFloat = 1) -> some View {
        padding(14)
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color(uiColor: .secondarySystemGroupedBackground)))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(stroke, lineWidth: width))
    }
}

/// Where a waiting session is, as its approval card says it everywhere: "USA Archery › Deploy
/// the site", or "SDHQ › Cache rules" for a project's session.
func deskContext(title: String, place: String?, subtitle: String?) -> String {
    [place.flatMap { $0 == title ? nil : $0 }, title, subtitle].compactMap { $0 }.joined(separator: " \u{203A} ")
}

/// A session waiting on you. An approval or plan is the one approval card (ApprovalPanel): Allow,
/// Allow for Session or Deny in place. Questions and a reply that asks: Open. The top of the
/// card opens the session; swipe it left (then tap Silence) or long-press it to silence it.
extension MobileStore {
    /// A Desk card's session, as the session lists have it, for its card inside the Desk card.
    func deskSession(_ id: UUID) -> Companion.ChatSummary? {
        chatSummary(id)
    }
}
