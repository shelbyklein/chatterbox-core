import PhotosUI
import SwiftUI

// The Desk on the phone and iPad: a board of what's to do, working, needing you, ready to mark
// complete, and done. plans/front-desk.md, plans/desk-board.md
// Tasks linked to threads (plans/work-threads.md): Working, Ready and Done are tasks by their
// thread's state; Needs you marks threads that aren't tasks (Make this a task); To do cards Link
// a thread; task cards Unlink from their menu.

/// The board's columns, left to right.
enum MobileDeskColumn: String, CaseIterable, Identifiable {
    // No Needs you column (Shelby, 2026-12-08): what waits on you leads Working; On hold before Review.
    case todo, working, onHold = "on-hold", ready, done
    var id: String { rawValue }

    var title: String {
        switch self {
        case .todo: "To do"
        case .working: "Working"
        case .ready: "Review"
        case .onHold: "On hold"
        case .done: "Done"
        }
    }
    /// On the phone's tabs.
    var short: String { title }
    /// A column with nothing in it: one quiet line.
    var empty: String {
        switch self {
        case .todo: "Nothing waiting to start."
        case .working: "Nothing running."
        case .ready: "Nothing finished to mark complete."
        case .onHold: "Put a task on hold from its menu."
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

    init(initialFilter: Companion.DeskTagFilter = .all, onBack: (() -> Void)? = nil) {
        self.initialFilter = initialFilter
        self.onBack = onBack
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
    private var columns: [MobileDeskColumn] { MobileDeskColumn.allCases.filter { $0 != .onHold || supportsHold } }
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

    private func count(_ column: MobileDeskColumn) -> Int {
        switch column {
        case .todo: incoming.count
        case .working: needsYou.count + working.count
        case .ready: ready.count
        case .onHold: held.count
        case .done: done.count
        }
    }

    private var wide: Bool { Self.isWide(width) }
    private var shown: MobileDeskColumn { column ?? (needsYou.isEmpty ? .todo : .working) }

    var body: some View {
        NavigationStack {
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
            .toolbar {
                if let onBack {
                    ToolbarItem(placement: .topBarLeading) {
                        Button(action: onBack) {
                            if wide {
                                HStack(spacing: 4) {
                                    Image(systemName: "chevron.left").font(.body.weight(.semibold))
                                    Text("Agents")
                                }
                            } else {
                                Image(systemName: "chevron.left").font(.body.weight(.semibold))
                            }
                        }
                        .accessibilityLabel("Back to Agents")
                        .accessibilityIdentifier("desk-back-to-agents")
                    }
                }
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
        // The phone opens on Working when something there needs you, else To do; then stays where it's put.
        .onChange(of: desk != nil, initial: true) { _, loaded in
            if loaded, column == nil { column = needsYou.isEmpty ? .todo : .working }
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
            if agent.scopeLabel.caseInsensitiveCompare(placeName) == .orderedSame { return true }
            if let matchedPlace, let id = matchedPlace.id?.uuidString, agent.scopeKind == "studio", agent.scopeID == id { return true }
            return false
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
                            .foregroundStyle(column == .working && !needsYou.isEmpty ? Color.attention : on ? Color.primary : Color.metadata)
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
                    guard !empty, !showedNeedsYou else { return }
                    showedNeedsYou = true
                    proxy.scrollTo(MobileDeskColumn.working, anchor: .center)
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
                    .foregroundStyle(column == .working && !needsYou.isEmpty ? Color(uiColor: .systemBackground) : Color.metadata)
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .background(Capsule().fill(column == .working && !needsYou.isEmpty ? Color.attention : Color.primary.opacity(0.08)))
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
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) { cards(column) }
                    .padding(.horizontal, 10).padding(.bottom, 12)
                    .animation(.easeOut(duration: 0.2), value: ids(column))
            }
            .refreshable { await refresh() }
        }
        .frame(width: Self.columnWidth)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Color.primary.opacity(0.04)))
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
            // What waits on you first, then what's running.
            ForEach(needsYou) { item in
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
                                wait: supportsHold ? item.task.map { task in { setHold(task, waiting: true) } } : nil)
            }
            ForEach(working) { item in
                DeskWorkingCard(item: item, open: { open(item.id) }, stale: store.isStale || loadProblem != nil,
                                unlink: item.task.map { task in { unlink(task) } },
                                writeBack: item.task.map { task in { writeBack(task) } },
                                editGoal: item.task.map { task in { editingGoal = GoalDraft(id: task, title: item.taskText ?? item.title, goal: item.goal ?? "") } })
            }
            if !silenced.isEmpty {
                DeskSilencedList(items: silenced, busy: unsilencing) { unsilence($0) }
            }
        case .ready:
            ForEach(ready) { item in
                DeskReadyCard(item: item, busy: busy.contains(item.task ?? item.id), swipes: !wide, open: { open(item.id) }, complete: { complete(item) }, silence: { silence(item) },
                              unlink: item.task.map { task in { unlink(task) } },
                              writeBack: item.task.map { task in { writeBack(task) } },
                              sync: { syncTask(item.task ?? item.id) },
                              editGoal: item.task.map { task in { editingGoal = GoalDraft(id: task, title: item.taskText ?? item.title, goal: item.goal ?? "") } },
                              hold: supportsHold ? item.task.map { task in { setHold(task) } } : nil,
                                wait: supportsHold ? item.task.map { task in { setHold(task, waiting: true) } } : nil)
            }
        case .onHold:
            ForEach(held) { item in
                MobileDeskHeldCard(item: item, busy: busy.contains(item.id),
                    resume: { setHold(item.id, resume: true) },
                    open: item.chatID.map { chat in { open(chat) } },
                    sync: { syncTask(item.id) },
                    setWaiting: supportsHold ? { setHold(item.id, waiting: $0) } : nil,
                    changePlace: item.chatID == nil ? { retaggingHeld = item } : nil,
                    editGoal: { editingGoal = GoalDraft(id: item.id, title: item.text, goal: item.goal ?? "") },
                    markDone: item.chatID == nil ? { markDoneTask(item.id) } : nil)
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
                DeskDoneCard(item: item, busy: reopening.contains(item.id) || dismissingDone.contains(item.id),
                             swipes: !wide, reopen: { reopen(item) }, dismiss: { dismissDone(item) },
                             writeBack: item.task.map { task in { writeBack(task) } })
            }
        }
    }

    private func ids(_ column: MobileDeskColumn) -> [UUID] {
        switch column {
        case .todo: incoming.map(\.id)
        case .working: needsYou.map(\.id) + working.map(\.id)
        case .ready: ready.map(\.id)
        case .onHold: held.map(\.id)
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

    /// Opens a session in its own tab, as a tapped notification does: on iPhone over that
    /// tab's list, on iPad beside it.
    private func open(_ chat: UUID) {
        Task {
            // The tab is chosen from the chat list; a new session may not be in it yet.
            if store.chatList?.groups.contains(where: { $0.chats.contains { $0.id == chat } }) != true { await store.loadChats() }
            MobilePushNotifications.shared.pendingChat = chat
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
                withAnimation { column = .working }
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
                if !resume { column = .onHold }
                else if updated.ready?.contains(where: { $0.task == task }) == true { column = .ready }
                else if updated.needsYou.contains(where: { $0.task == task }) { column = .working }
                else if updated.working.contains(where: { $0.task == task }) { column = .working }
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
private struct DeskPlaceTag: View {
    let name: String
    var body: some View { DeskScopeTag(name: name) }
}

/// A card's surface: the grouped background's raised fill, with a hairline (or `stroke`).
private extension View {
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
private struct DeskWaitingCard: View {
    let item: Companion.DeskWaiting
    let busy: Bool
    /// Side by side, a sideways drag scrolls the board instead: no swipe.
    var swipes = true
    let open: () -> Void
    let decide: (String) -> Void
    let silence: () -> Void
    /// The Mac keeps tasks: a thread that isn't one says so, with Make this a task.
    var hasTasks = false
    var makeTask: () -> Void = {}
    var unlink: (() -> Void)? = nil
    var writeBack: (() -> Void)? = nil
    var sync: (() -> Void)? = nil
    var completeChat: () -> Void = {}
    var editGoal: (() -> Void)? = nil

    private var decides: Bool { item.kind == "approval" || item.kind == "plan" }
    /// Where it is shows as the tag above, so the title line names only the session (its own
    /// subtitle when the session is the project itself, named as the tag is).
    private var context: String {
        if let place = item.place, place == item.title, let subtitle = item.subtitle { return subtitle }
        return deskContext(title: item.title, place: nil, subtitle: item.subtitle)
    }

    var hold: (() -> Void)? = nil
    /// On hold because you're waiting for someone's response.
    var wait: (() -> Void)? = nil

    var body: some View {
        DeskSwipe(action: .silence, id: item.id.uuidString, enabled: swipes, fullSwipe: false, perform: silence) { taps in card(taps) }
    }

    /// The card; its buttons go through `taps`, so letting go of a swipe doesn't press them.
    private func card(_ taps: DeskSwipeTaps) -> some View {
        let id = item.id.uuidString
        return VStack(alignment: .leading, spacing: 12) {
            if let place = item.place { DeskPlaceTag(name: place) }
            if decides {
                ApprovalPanel(context: context, ask: item.text, command: item.detail, isPlan: item.kind == "plan", busy: busy,
                              identifier: { $0 == "open-card" ? "desk-waiting-\(id)" : "desk-\($0)-\(id)" },
                              decide: decide, taps: { taps($0) }, open: open)
                    .accessibilityAction(named: "Silence", silence)
                HStack(spacing: 6) {
                    Button(action: taps(open)) { Label("Open", systemImage: "arrow.up.forward") }
                        .buttonStyle(.bordered)
                        .accessibilityLabel("Open")
                        .accessibilityIdentifier("desk-open-\(id)")
                    if let sync {
                        Button(action: taps(sync)) { Label("Sync", systemImage: "arrow.triangle.2.circlepath") }
                            .buttonStyle(.bordered)
                            .disabled(busy)
                            .accessibilityLabel("Sync updates")
                            .accessibilityIdentifier("desk-waiting-sync-\(id)")
                    }
                }
                .controlSize(.small)
                .font(.subheadline.weight(.medium))
            } else {
                // Not a button: a touch on the text (often a scroll starting) does nothing; Open opens.
                    VStack(alignment: .leading, spacing: 5) {
                        Label(WaitingKind.title(item.kind), systemImage: WaitingKind.icon(item.kind))
                            .font(.caption.weight(.semibold)).foregroundStyle(Color.attention)
                        Text(context).font(.subheadline.weight(.semibold)).lineLimit(2).multilineTextAlignment(.leading)
                            .accessibilityIdentifier("desk-context-\(id)")
                        Text(item.text).font(.callout).lineLimit(4).multilineTextAlignment(.leading)
                        if let questions = item.questions, questions.count > 1 {
                            Text("\(questions.count) questions").font(.caption).foregroundStyle(Color.metadata)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .accessibilityElement(children: .combine)
                    .accessibilityAction(named: "Open", open)
                    .accessibilityAction(named: "Silence", silence)
                    .accessibilityIdentifier("desk-waiting-\(id)")
                HStack(spacing: 6) {
                    Button(action: taps(open)) { Label("Open", systemImage: "arrow.up.forward") }
                        .buttonStyle(.bordered)
                        .accessibilityLabel("Open")
                        .accessibilityIdentifier("desk-open-\(id)")
                    if let sync {
                        Button(action: taps(sync)) { Label("Sync", systemImage: "arrow.triangle.2.circlepath") }
                            .buttonStyle(.bordered)
                            .disabled(busy)
                            .accessibilityLabel("Sync updates")
                            .accessibilityIdentifier("desk-waiting-sync-\(id)")
                    }
                }
                .controlSize(.small)
                .font(.subheadline.weight(.medium))
            }
            if item.autoStarted == true { MobileDeskAutoStartedTag() }
            MobileDeskSourceLine(id: (item.task ?? item.chatID).uuidString, origin: item.origin, check: item.check,
                                 matchLabel: "Mark Complete", match: completeChat, writeBack: writeBack, taps: { taps($0) })
            if let task = item.taskText, item.task != nil {
                DeskTaskLine(text: task)
            } else if hasTasks {
                HStack(spacing: 8) {
                    Text("Not a task").font(.caption).foregroundStyle(Color.metadata)
                    Button("Make this a task", action: taps(makeTask))
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.borderless)
                        .accessibilityIdentifier("desk-make-task-\(item.chatID.uuidString)")
                    Spacer(minLength: 0)
                }
            }
            if let goal = item.goal, !goal.isEmpty {
                MobileDeskGoalLine(goal: goal, edit: editGoal.map { action in taps(action) })
                    .accessibilityIdentifier("desk-goal-\(item.id.uuidString)")
            }
        }
        // Visible in both modes: the amber that reads on white, yellow on dark.
        .deskCard(stroke: Color.attention.opacity(0.8), width: 1.5)
        .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: 16, style: .continuous))
        .contextMenu {
            Button("Open", systemImage: "arrow.up.forward.square", action: open)
            if let editGoal { Button(item.goal == nil ? "Set Goal…" : "Edit Goal…", systemImage: "target", action: editGoal) }
            if let sync { Button("Sync Updates", systemImage: "arrow.triangle.2.circlepath", action: sync) }
            if let wait { Button("Waiting for response", systemImage: "ellipsis.bubble", action: wait) }
            if let hold { Button("Put on hold", systemImage: "pause.circle", action: hold) }
            if let unlink { Button("Unlink Task", systemImage: "link", action: unlink) }
            else if hasTasks { Button("Make This a Task", systemImage: "checklist", action: makeTask) }
            Button("Silence", systemImage: "bell.slash", action: silence)
        }
    }
}

/// The foot of Needs you: what was silenced, folded into one quiet row ("2 silenced"); opened,
/// each with Unsilence, which puts it back on the Desk on every device.
private struct DeskSilencedList: View {
    let items: [Companion.DeskWaiting]
    let busy: Set<String>
    let unsilence: (Companion.DeskWaiting) -> Void
    @State private var open = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button { withAnimation(.easeOut(duration: 0.2)) { open.toggle() } } label: {
                HStack(spacing: 8) {
                    Image(systemName: "bell.slash")
                    Text("\(items.count) silenced")
                    Spacer(minLength: 8)
                    Image(systemName: "chevron.right").font(.caption.weight(.semibold)).rotationEffect(.degrees(open ? 90 : 0))
                }
                .font(.subheadline.weight(.medium)).foregroundStyle(Color.metadata)
                .padding(.horizontal, 14).padding(.vertical, 11)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(items.count) silenced")
            .accessibilityValue(open ? "Shown" : "Hidden")
            .accessibilityHint("Things taken off the Desk that still wait in their sessions")
            .accessibilityIdentifier("desk-silenced-row")
            if open {
                ForEach(items) { item in
                    Divider().padding(.leading, 14)
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(deskContext(title: item.title, place: item.place, subtitle: item.subtitle)).font(.subheadline.weight(.medium)).lineLimit(1)
                            Text("\(WaitingKind.title(item.kind)): \(item.text)").font(.caption).foregroundStyle(Color.metadata).lineLimit(2)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityElement(children: .combine)
                        Button("Unsilence") { unsilence(item) }
                            .buttonStyle(.bordered).controlSize(.small)
                            .disabled(busy.contains(MobileDeskView.silenceKey(item)))
                            .accessibilityIdentifier("desk-unsilence-\(item.id.uuidString)")
                    }
                    .padding(.horizontal, 14).padding(.vertical, 9)
                }
            }
        }
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.primary.opacity(0.04)))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.primary.opacity(0.08)))
        .padding(.top, 6)
    }
}

/// A session working now: its name, place and what it's doing; a tap (or Open) opens it.
private struct DeskWorkingCard: View {
    @Environment(MobileStore.self) private var store
    let item: Companion.DeskWorking
    let open: () -> Void
    /// The Mac can't be reached: as last seen, not spinning.
    var stale = false
    var unlink: (() -> Void)? = nil
    var writeBack: (() -> Void)? = nil
    var editGoal: (() -> Void)? = nil

    var body: some View {
        let session = store.deskSession(item.id)
        VStack(alignment: .leading, spacing: 12) {
            if let session {
                // The session itself, as its own card (Shelby, 2026-12-08): agent, title, what it's
                // doing and its spinner, in place of the lines and Open below; a tap opens it.
                if let place = item.place { DeskPlaceTag(name: place) }
                ChatCard(chat: session, activity: item.activity, embedded: true, identifier: "desk-working-\(item.id.uuidString)", open: open)
                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.primary.opacity(0.05)))
                if let task = item.taskText, ![item.title, item.subtitle].contains(task) { DeskTaskLine(text: task) }
                if let goal = item.goal, !goal.isEmpty {
                    MobileDeskGoalLine(goal: goal)
                        .accessibilityIdentifier("desk-goal-\(item.id.uuidString)")
                }
            } else {
            Button(action: open) {
                VStack(alignment: .leading, spacing: 6) {
                    if let place = item.place { DeskPlaceTag(name: place) }
                    HStack(spacing: 8) {
                        if stale {
                            Label("Last seen working", systemImage: "clock")
                                .font(.caption.weight(.semibold)).foregroundStyle(Color.metadata).lineLimit(1)
                        } else {
                            ProgressView().controlSize(.mini)
                            Text(item.since.map { "Working · \(MobileDeskView.ago($0))" } ?? "Working")
                                .font(.caption.weight(.semibold)).foregroundStyle(Color.metadata).lineLimit(1)
                        }
                        Spacer(minLength: 8)
                    }
                    Text(item.title).font(.headline).lineLimit(2).multilineTextAlignment(.leading)
                    if let subtitle = item.subtitle {
                        Text(subtitle).font(.subheadline.weight(.medium)).lineLimit(2).multilineTextAlignment(.leading)
                    }
                    if let task = item.taskText, ![item.title, item.subtitle].contains(task) { DeskTaskLine(text: task) }
                    if let goal = item.goal, !goal.isEmpty {
                        MobileDeskGoalLine(goal: goal)
                            .accessibilityIdentifier("desk-goal-\(item.id.uuidString)")
                    }
                    if let activity = item.activity, !activity.isEmpty {
                        Text(activity).font(.subheadline).foregroundStyle(Color.metadata).lineLimit(2).multilineTextAlignment(.leading)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(item.title)\(item.subtitle.map { ", " + $0 } ?? ""), \(stale ? "last seen working" : "working")\(item.place.flatMap { $0 != item.title ? ", in \($0)" : nil } ?? "")\(item.activity.map { ": " + $0 } ?? "")")
            .accessibilityHint("Opens the session")
            .accessibilityIdentifier("desk-working-\(item.id.uuidString)")
            }
            if item.autoStarted == true { MobileDeskAutoStartedTag() }
            if let agentName = item.agentName {
                MobileDeskAgentMetaLine(name: agentName, note: item.lastAgentNote, at: item.lastUpdatedByAgentAt)
            }
            MobileDeskSourceLine(id: (item.task ?? item.id).uuidString, origin: item.origin, check: item.check, writeBack: writeBack)
            if session == nil {
                Button("Open", action: open)
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("desk-working-open-\(item.id.uuidString)")
            }
        }
        .deskCard()
        .contextMenu {
            Button("Open", systemImage: "arrow.up.forward.square", action: open)
            if let editGoal { Button(item.goal == nil ? "Set Goal…" : "Edit Goal…", systemImage: "target", action: editGoal) }
            if let unlink { Button("Unlink Task", systemImage: "link", action: unlink) }
        }
    }
}

/// A session that finished and asks nothing: Mark Complete (or swipe it left) archives it into
/// Done; long-press for Open, Mark Complete and Silence (hidden until something new happens).
private struct DeskReadyCard: View {
    @Environment(MobileStore.self) private var store
    let item: Companion.DeskReady
    var busy = false
    /// Side by side, a sideways drag scrolls the board instead: no swipe.
    var swipes = true
    let open: () -> Void
    let complete: () -> Void
    let silence: () -> Void
    var unlink: (() -> Void)? = nil
    var writeBack: (() -> Void)? = nil
    var sync: (() -> Void)? = nil
    var editGoal: (() -> Void)? = nil

    var hold: (() -> Void)? = nil
    /// On hold because you're waiting for someone's response.
    var wait: (() -> Void)? = nil

    @AppStorage(Companion.DeskCardExpansion.key) private var openCards = ""
    private var expanded: Bool { Companion.DeskCardExpansion.isOpen(item.id, in: openCards) }

    var body: some View {
        DeskSwipe(action: .complete, id: item.id.uuidString, enabled: swipes, perform: complete) { taps in card(taps) }
    }

    private func card(_ taps: DeskSwipeTaps) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if let place = item.place { DeskPlaceTag(name: place) }
            // An accordion: the title and the buttons; a tap on the title shows the rest. The
            // details themselves aren't a button (a touch there is often a scroll starting).
            MobileDeskCardTitle(title: Companion.deskTitle(item.title, task: item.taskText), expanded: expanded,
                                toggle: taps { openCards = Companion.DeskCardExpansion.toggled(item.id, in: openCards) })
                .accessibilityAction(named: "Open", open)
                .accessibilityAction(named: "Mark Complete", complete)
                .accessibilityAction(named: "Silence", silence)
                .accessibilityIdentifier("desk-ready-\(item.id.uuidString)")
            // The session itself, as its own card, in place of Open (Shelby, 2026-12-08).
            if let session = store.deskSession(item.id) {
                ChatCard(chat: session, embedded: true, identifier: "desk-ready-open-\(item.id.uuidString)", open: taps(open))
                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.primary.opacity(0.05)))
            }
            if expanded {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        // The icon carries the color; the words stay readable in light mode.
                        Label { Text("Finished \(MobileDeskView.ago(item.finishedAt))").foregroundStyle(Color.metadata) } icon: {
                            Image(systemName: "checkmark.circle").foregroundStyle(.green)
                        }
                        .font(.caption.weight(.semibold)).lineLimit(1)
                        Spacer(minLength: 8)
                    }
                    if let subtitle = item.subtitle {
                        Text(subtitle).font(.subheadline.weight(.medium)).lineLimit(2).multilineTextAlignment(.leading)
                    }
                    if let task = item.taskText, ![Companion.deskTitle(item.title, task: item.taskText), item.title, item.subtitle].contains(task) { DeskTaskLine(text: task) }
                    if let goal = item.goal, !goal.isEmpty {
                        MobileDeskGoalLine(goal: goal, edit: editGoal.map { action in taps(action) })
                            .accessibilityIdentifier("desk-goal-\(item.id.uuidString)")
                    }
                    Text(item.text).font(.subheadline).foregroundStyle(Color.metadata).lineLimit(3).multilineTextAlignment(.leading)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("desk-ready-details-\(item.id.uuidString)")
            // What it made: links open in Safari; files and images are in the session.
            if let assets = item.assets, !assets.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(assets, id: \.self) { asset in
                        Button(action: taps {
                            if let link = asset.url.flatMap(URL.init(string:)) { UIApplication.shared.open(link) } else { open() }
                        }) {
                            Label(asset.title, systemImage: asset.kind == "image" ? "photo" : asset.kind == "link" ? "link" : "doc")
                                .font(.subheadline).lineLimit(1).truncationMode(.middle)
                        }
                        .buttonStyle(.borderless)
                    }
                }
                .accessibilityIdentifier("desk-ready-assets-\(item.id.uuidString)")
            }
            if item.autoStarted == true { MobileDeskAutoStartedTag() }
            if let reason = item.suggestedDoneReason, !reason.isEmpty {
                MobileDeskSuggestDoneBanner(reason: reason, markDone: taps(complete))
            }
            if let agentName = item.agentName {
                MobileDeskAgentMetaLine(name: agentName, note: item.lastAgentNote, at: item.lastUpdatedByAgentAt)
            }
            MobileDeskSourceLine(id: (item.task ?? item.id).uuidString, origin: item.origin, check: item.check,
                                 writeBack: writeBack, taps: { taps($0) })
            }
            // Small, one-line buttons with short labels, so the row stays one compact line.
            HStack(spacing: 6) {
                ViewThatFits(in: .horizontal) {
                    readyActionRow(taps, compact: false)
                    readyActionRow(taps, compact: true)
                }
                Spacer(minLength: 0)
                // Complete: a green check at the right end (Shelby, 2026-11-23), whatever fits left of it.
                Button(action: taps(complete)) { Image(systemName: "checkmark").fontWeight(.bold).padding(.horizontal, 4) }
                    .buttonStyle(.borderedProminent)
                    .tint(.green)
                    .accessibilityLabel("Mark Complete")
                    .accessibilityIdentifier("desk-complete-\(item.id.uuidString)")
            }
            .controlSize(.small)
            .font(.subheadline.weight(.medium))
            .lineLimit(1)
            .fixedSize(horizontal: false, vertical: true)
        }
        .deskCard()
        .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: 16, style: .continuous))
        .contextMenu {
            Button("Open", systemImage: "arrow.up.forward.square", action: open)
            if let editGoal { Button(item.goal == nil ? "Set Goal…" : "Edit Goal…", systemImage: "target", action: editGoal) }
            if let sync { Button("Sync Updates", systemImage: "arrow.triangle.2.circlepath", action: sync) }
            if let wait { Button("Waiting for response", systemImage: "ellipsis.bubble", action: wait) }
            if let hold { Button("Put on hold", systemImage: "pause.circle", action: hold) }
            Button("Mark Complete", systemImage: "checkmark.circle", action: complete)
            if let unlink { Button("Unlink Task", systemImage: "link", action: unlink) }
            Button("Silence", systemImage: "bell.slash", action: silence)
        }
    }

    private func readyActionRow(_ taps: DeskSwipeTaps, compact: Bool) -> some View {
        HStack(spacing: compact ? 4 : 6) {
            if store.deskSession(item.id) == nil {
                Button(action: taps(open)) { Label("Open", systemImage: "arrow.up.forward") }
                    .buttonStyle(.bordered)
                    .accessibilityLabel("Open")
                    .accessibilityIdentifier("desk-ready-open-\(item.id.uuidString)")
            }
            if let sync {
                Button(action: taps(sync)) {
                    if compact { Image(systemName: "arrow.triangle.2.circlepath") }
                    else { Label("Sync", systemImage: "arrow.triangle.2.circlepath") }
                }
                .buttonStyle(.bordered)
                .disabled(busy)
                .accessibilityLabel("Sync updates")
                .accessibilityHint("Check email and ClickUp for updates just for this task")
                .accessibilityIdentifier("desk-ready-sync-\(item.id.uuidString)")
            }
            // Waiting on someone's reply: off Review until resumed.
            // Asks why: waiting for someone's response, or just on hold.
            if let hold {
                Menu {
                    if let wait { Button("Waiting for response", systemImage: "ellipsis.bubble", action: taps(wait)) }
                    Button("On hold", systemImage: "pause.circle", action: taps(hold))
                } label: {
                    if compact { Image(systemName: "pause") }
                    else { Label("Hold", systemImage: "pause") }
                }
                    .buttonStyle(.bordered)
                    .accessibilityLabel("On Hold")
                    .accessibilityIdentifier("desk-ready-hold-\(item.id.uuidString)")
            }
        }
        .fixedSize(horizontal: !compact, vertical: false)
    }
}

/// A session marked complete this week (archived): Reopen brings it back; Dismiss clears it from Done.
private struct DeskDoneCard: View {
    let item: Companion.DeskDone
    let busy: Bool
    var swipes = false
    let reopen: () -> Void
    let dismiss: () -> Void
    var writeBack: (() -> Void)? = nil

    var body: some View {
        DeskSwipe(action: .dismiss, id: item.id.uuidString, enabled: swipes, fullSwipe: true, perform: dismiss) { taps in
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top, spacing: 10) {
                    VStack(alignment: .leading, spacing: 4) {
                        if let place = item.place { DeskPlaceTag(name: place) }
                        Label("Completed \(MobileDeskView.ago(item.completedAt))", systemImage: "checkmark.circle.fill")
                            .font(.caption.weight(.medium)).foregroundStyle(Color.metadata).lineLimit(1)
                        Text(item.title).font(.subheadline.weight(.semibold)).foregroundStyle(Color.metadata).lineLimit(2)
                        if let subtitle = item.subtitle {
                            Text(subtitle).font(.footnote).foregroundStyle(Color.metadata).lineLimit(1)
                        }
                        if let task = item.taskText, ![item.title, item.subtitle].contains(task) { DeskTaskLine(text: task) }
                        if let goal = item.goal, !goal.isEmpty {
                            MobileDeskGoalLine(goal: goal, quiet: true)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("desk-done-\(item.id.uuidString)")
                    HStack(spacing: 6) {
                        Button("Reopen", action: taps(reopen))
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(busy)
                            .accessibilityIdentifier("desk-reopen-\(item.id.uuidString)")
                        Button(action: taps(dismiss)) {
                            Image(systemName: "xmark")
                                .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(busy)
                        .accessibilityLabel("Dismiss")
                        .accessibilityHint("Removes this card from Done while keeping its archived session")
                        .accessibilityIdentifier("desk-dismiss-\(item.id.uuidString)")
                    }
                }
                MobileDeskSourceLine(id: (item.task ?? item.id).uuidString, origin: item.origin, check: item.check, writeBack: writeBack.map { taps($0) })
            }
            .deskCard()
            .contextMenu {
                Button("Reopen", systemImage: "arrow.uturn.backward", action: reopen)
                Button("Dismiss from Done", systemImage: "xmark", action: dismiss)
            }
        }
    }
}

/// Whether a card's button may act: not while it's swiped, nor as the swipe lets go (a
/// button under the finger would otherwise take the release as a tap).
final class DeskSwipeTaps {
    fileprivate var swiping = false
    fileprivate var open = false
    fileprivate var endedAt = Date.distantPast
    var allowed: Bool { !swiping && !open && Date().timeIntervalSince(endedAt) > 0.35 }
    /// The action, when a tap is a tap.
    func callAsFunction(_ action: @escaping () -> Void) -> () -> Void {
        { [weak self] in if self?.allowed ?? true { action() } }
    }
}

/// Swipe a card left to show its main action (Remove on To do, Silence on Needs you, Mark
/// Complete on Ready); a tap on it does it. Mark Complete also goes all the way across to do it,
/// as a list row's swipe actions do (the Desk is a scroll view of cards, not a list); Remove and
/// Silence never do. A tap on an
/// open card closes it. Only one column at a time (a phone): side by side, sideways drags
/// scroll the board.
private struct DeskSwipe<Content: View>: View {
    enum Action {
        case silence, complete, remove, dismiss
        var title: String {
            switch self { case .silence: "Silence"; case .complete: "Complete"; case .remove: "Remove"; case .dismiss: "Dismiss" }
        }
        var icon: String {
            switch self { case .silence: "bell.slash.fill"; case .complete: "checkmark.circle.fill"; case .remove: "trash.fill"; case .dismiss: "xmark" }
        }
        var tint: Color {
            switch self { case .silence: .indigo; case .complete: .green; case .remove: .red; case .dismiss: .gray }
        }
        /// The revealed button's identifier, before the card's id.
        var identifier: String {
            switch self { case .silence: "desk-silence-"; case .complete: "desk-swipe-complete-"; case .remove: "desk-swipe-remove-"; case .dismiss: "desk-swipe-dismiss-" }
        }
    }
    let action: Action
    let id: String
    /// Off: just the card (the long-press menu still has the action).
    var enabled = true
    /// All the way across does it, without a tap. Off for Silence: it takes something waiting off
    /// the Desk, so it needs the tap (and has Undo).
    var fullSwipe = true
    let perform: () -> Void
    @ViewBuilder let content: (DeskSwipeTaps) -> Content
    @State private var taps = DeskSwipeTaps()
    /// How far the card is moved left (negative), and where it rests (0 or open).
    @State private var offset: CGFloat = 0
    @State private var resting: CGFloat = 0
    /// Decided once per drag: sideways swipes the card, up and down scrolls.
    @State private var sideways: Bool?
    @State private var width: CGFloat = 0
    /// Past the point where letting go does it.
    @State private var armed = false
    /// How far an open card moves, and the space between it and the button.
    private let reveal: CGFloat = 96
    private let gap: CGFloat = 8
    private var commit: CGFloat { max(reveal + 70, width * 0.5) }

    @ViewBuilder var body: some View {
        if enabled { swipeable } else { content(taps) }
    }

    private var swipeable: some View {
        content(taps)
            .overlay {
                if resting < 0 { Color.clear.contentShape(Rectangle()).onTapGesture(perform: close) }
            }
            .offset(x: offset)
            .background(alignment: .trailing) { if offset < 0 { button } }
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            .modifier(SwipeRecognizer(drag: drag, moved: moved, finished: finished))
            .sensoryFeedback(.impact(weight: .medium), trigger: armed) { _, now in now }
    }

    private var button: some View {
        Button(action: now) {
            VStack(spacing: 4) {
                Image(systemName: action.icon).font(.title3)
                Text(action.title).font(.caption.weight(.semibold))
            }
            .foregroundStyle(.white)
            .frame(width: reveal - gap)
            .frame(width: max(reveal, -offset) - gap, alignment: armed ? .leading : .center)
            .frame(maxHeight: .infinity)
            .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(action.tint))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(action.identifier + id)
    }

    /// iOS 17's fallback (SwipeRecognizer): a SwiftUI drag, which can keep the list from scrolling.
    private var drag: some Gesture {
        DragGesture(minimumDistance: 14)
            .onChanged { value in
                if sideways == nil { sideways = abs(value.translation.width) > abs(value.translation.height) * 1.2 }
                guard sideways == true else { return }
                moved(value.translation.width)
            }
            .onEnded { value in
                defer { sideways = nil }
                guard sideways == true else { return }
                finished(value.translation.width, predicted: value.predictedEndTranslation.width)
            }
    }

    private func moved(_ dx: CGFloat) {
        taps.swiping = true
        // Without a full swipe, it stops a little past the button.
        let x = max(fullSwipe ? -.infinity : -(reveal + 36), min(0, resting + dx))
        offset = x
        armed = fullSwipe && -x > commit
    }

    private func finished(_ dx: CGFloat, predicted: CGFloat) {
        taps.swiping = false
        taps.endedAt = Date()
        let x = resting + dx
        if fullSwipe, -x > commit {
            now()
        } else if -x > reveal / 2 || -(resting + predicted) > reveal {
            withAnimation(.spring(duration: 0.25)) { offset = -reveal; resting = -reveal }
            taps.open = true
            armed = false
        } else {
            close()
        }
    }

    private func close() {
        withAnimation(.spring(duration: 0.25)) { offset = 0; resting = 0 }
        taps.open = false
        armed = false
    }

    /// Slides off, then goes; back in place if it's still here (it didn't go through).
    private func now() {
        withAnimation(.easeOut(duration: 0.2)) { offset = -(width + 40) }
        resting = 0
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
            perform()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { close() }
        }
    }
}

/// Work waiting to be placed: where the Desk proposes it goes, and why.
private struct DeskRequestCard: View {
    @State private var noteOpen = false
    @Environment(\.deskScopeColors) private var scopeColors
    let request: Companion.DeskRequest
    let place: Companion.DeskPlace?
    /// Picked here from the place chip, instead of the Desk's proposal.
    let changed: Bool
    let busy: Bool
    /// Side by side, a sideways drag scrolls the board instead: no swipe.
    var swipes = true
    let start: () -> Void
    let change: () -> Void
    /// Takes it off the Desk (the service's ignore).
    let ignore: () -> Void
    /// Done outside Chatterbox: straight to Done, no thread.
    var markDone: (() -> Void)? = nil
    /// Link a thread already in its place; nil from a Mac older than tasks, or with no place.
    var link: (() -> Void)? = nil
    /// The card's offer to change its ClickUp task or draft the email reply.
    var writeBack: (() -> Void)? = nil
    /// Check email and ClickUp just for this task.
    var sync: (() -> Void)? = nil
    var editGoal: (() -> Void)? = nil

    private var source: String {
        switch request.source {
        case "you": "From you"
        case "claude": "From Claude"
        default: "From \(request.source.capitalized)"
        }
    }

    var hold: (() -> Void)? = nil
    /// On hold because you're waiting for someone's response.
    var wait: (() -> Void)? = nil

    var body: some View {
        DeskSwipe(action: .remove, id: request.id.uuidString, enabled: swipes && !busy, fullSwipe: false, perform: ignore) { taps in card(taps) }
            .contextMenu {
                if let editGoal { Button(request.goal == nil ? "Set Goal…" : "Edit Goal…", systemImage: "target", action: editGoal) }
                if let sync { Button("Sync Updates", systemImage: "arrow.triangle.2.circlepath", action: sync) }
                if let wait { Button("Waiting for response", systemImage: "ellipsis.bubble", action: wait) }
            if let hold { Button("Put on hold", systemImage: "pause.circle", action: hold) }
            }
    }

    /// The card; its buttons go through `taps`, so letting go of a swipe doesn't press them.
    private var ageText: String {
        let age = MobileDeskView.ago(request.createdAt)
        let prefix = request.agentName != nil || request.suggested == true ? "Agent" : nil
        return [prefix, age].compactMap { $0 }.joined(separator: " \u{00B7} ")
    }

    private func card(_ taps: DeskSwipeTaps) -> some View {
        let note = request.note?.trimmingCharacters(in: .whitespacesAndNewlines)
        let goal = request.goal?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasNote = note.map { !$0.isEmpty } ?? false
        let hasGoal = goal.map { !$0.isEmpty } ?? false
        return VStack(alignment: .leading, spacing: 10) {
            // Top row: scope/place picker on the left, quiet age on the right.
            HStack(spacing: 8) {
                Button(action: taps(change)) {
                    let tint = place.map { DeskScopeColor.color($0.name, in: scopeColors) }
                    HStack(spacing: 6) {
                        Image(systemName: MobileDeskPlaces.icon(place))
                        Text(place?.name ?? "Choose a place").lineLimit(1)
                        Image(systemName: "chevron.up.chevron.down").font(.caption2.weight(.semibold))
                    }
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(tint ?? Color.metadata)
                    .padding(.horizontal, 12).padding(.vertical, 7)
                    .background(Capsule().fill(tint?.opacity(0.18) ?? Color.primary.opacity(0.06)))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(place.map { "Place: \($0.name)\(changed ? ", changed" : "")" } ?? "Choose a place")
                .accessibilityHint("Shows the Studios and projects it could go to")
                .accessibilityIdentifier("desk-place-\(request.id.uuidString)")
                Spacer(minLength: 4)
                Text(ageText)
                    .font(.caption)
                    .foregroundStyle(Color.metadata)
                    .lineLimit(1)
            }
            Text(request.text)
                .font(.body).lineLimit(5)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let confidence = request.confidence {
                MobileDeskConfidenceLine(confidence: confidence)
                    .accessibilityIdentifier("desk-confidence-\(request.id.uuidString)")
            }
            if hasNote, let note {
                VStack(alignment: .leading, spacing: 6) {
                    Text(note).font(.footnote).foregroundStyle(Color.metadata)
                        .lineLimit(noteOpen ? nil : 2)
                        .fixedSize(horizontal: false, vertical: true)
                    if noteOpen, hasGoal, let goal {
                        Button(action: editGoal.map { taps($0) } ?? {}) {
                            Label(goal, systemImage: "target")
                                .font(.caption)
                                .foregroundStyle(Color.accentColor)
                                .multilineTextAlignment(.leading)
                        }
                        .buttonStyle(.plain)
                        .disabled(editGoal == nil)
                        .accessibilityIdentifier("desk-goal-\(request.id.uuidString)")
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture { withAnimation(.easeOut(duration: 0.15)) { noteOpen.toggle() } }
                .accessibilityHint(noteOpen ? "Shows less" : "Shows the whole note")
            } else if hasGoal, let goal {
                Button(action: editGoal.map { taps($0) } ?? {}) {
                    Label(goal, systemImage: "target")
                        .font(.footnote)
                        .foregroundStyle(Color.metadata)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain)
                .disabled(editGoal == nil)
                .accessibilityIdentifier("desk-goal-\(request.id.uuidString)")
            }
            if let reason = request.suggestedDoneReason, !reason.isEmpty, let markDone {
                MobileDeskSuggestDoneBanner(reason: reason, markDone: taps(markDone))
            }
            MobileDeskSourceLine(id: request.id.uuidString, origin: request.origin, check: request.check,
                                 writeBack: writeBack, taps: { taps($0) })
            if busy {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Working on it…").font(.footnote).foregroundStyle(Color.metadata)
                }
            } else {
                actionRow(taps, compact: true)
            }
        }
        .deskCard()
    }

    private func actionRow(_ taps: DeskSwipeTaps, compact: Bool) -> some View {
        HStack(spacing: compact ? 4 : 8) {
            startButton(taps)
            if let link {
                Button(action: taps(link)) {
                    if compact { Image(systemName: "link") } else { Text("Link\u{2026}") }
                }
                .buttonStyle(.bordered)
                .accessibilityLabel("Link a thread")
                .accessibilityIdentifier("desk-link-\(request.id.uuidString)")
            }
            if let sync {
                Button(action: taps(sync)) {
                    if compact { Image(systemName: "arrow.triangle.2.circlepath") } else { Label("Sync", systemImage: "arrow.triangle.2.circlepath") }
                }
                .buttonStyle(.bordered)
                .accessibilityLabel("Sync updates")
                .accessibilityHint("Check email and ClickUp for updates just for this task")
                .accessibilityIdentifier("desk-request-sync-\(request.id.uuidString)")
            }
            Spacer(minLength: 0)
            if let markDone {
                Button(action: taps(markDone)) {
                    if compact { Image(systemName: "checkmark").frame(width: 32, height: 32) } else { Label("Done", systemImage: "checkmark") }
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Mark done")
                .accessibilityHint("Done outside Chatterbox: moves it to Done without starting a thread")
                .accessibilityIdentifier("desk-done-\(request.id.uuidString)")
            }
            removeButton(taps, compact: compact)
        }
        .lineLimit(1)
        .fixedSize(horizontal: !compact, vertical: false)
    }

    // The place chip above changes the place; with none yet, Start asks for one first.
    private func startButton(_ taps: DeskSwipeTaps) -> some View {
        Button("Start", action: taps(start))
            .buttonStyle(.borderedProminent)
            .lineLimit(1).fixedSize()
            .accessibilityHint(place == nil ? "Choose a place, then start" : "Choose the model, or continue a session already there")
            .accessibilityIdentifier("desk-start-\(request.id.uuidString)")
    }

    private func removeButton(_ taps: DeskSwipeTaps, compact: Bool = false) -> some View {
        Button(action: taps(ignore)) {
            if compact { Image(systemName: "trash").frame(width: 32, height: 32) } else { Text("Remove") }
        }
            .buttonStyle(.borderless)
            .accessibilityLabel("Remove")
            .foregroundStyle(Color.metadata)
            .accessibilityHint("Takes it off the Desk")
            .accessibilityIdentifier("desk-ignore-\(request.id.uuidString)")
    }
}

/// Start's step: where it goes (with Change), the model it runs on, and a session already
/// there doing the same work to continue instead (a clear match is chosen). The model shows
/// the chosen session's own (or a new session's there, as New Chat would start it) until one
/// is picked here; continuing on another switches that session to it. Start sends the
/// choice; nothing opens.
private struct MobileDeskStartSheet: View {
    let request: Companion.DeskRequest
    @State var place: Companion.DeskPlace
    var placeChanged = false
    /// A place picked here, for the card too.
    let changed: (Companion.DeskPlace) -> Void
    let start: (Companion.DeskStartRequest, String) -> Void
    @Environment(MobileStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    /// Sessions in the place like this work; nil while they load.
    @State private var threads: [Companion.DeskThread]?
    /// The session to continue; nil: a new one.
    @State private var continuing: UUID?
    /// The model shown: the choice's own, or with the picks made here.
    @State private var options: Companion.ChatOptions?
    /// The chosen session's own model (or a new session's), to tell a switch.
    @State private var base: Companion.ChatOptions?
    /// Picked here by hand; then choosing another session keeps them.
    @State private var picks = Companion.SettingsRequest()
    @State private var browsing: String?
    @State private var problem: String?
    @State private var changingPlace = false
    /// The task's name, editable before it starts; nil: as it is.
    @State private var name: String?

    private var placeKey: String { "\(place.kind)|\(place.id?.uuidString ?? place.name)" }
    private var continued: Companion.DeskThread? { threads?.first { $0.id == continuing } }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    // Its name: the task and its new thread take it (Shelby, November 24).
                    TextField("Name", text: Binding(get: { name ?? request.text }, set: { name = $0 }))
                        .submitLabel(.done)
                        .accessibilityIdentifier("desk-start-name")
                    if let note = request.note, !note.isEmpty {
                        Text(note).font(.footnote).foregroundStyle(.secondary).lineLimit(3)
                    }
                }
                Section("Place") {
                    HStack(spacing: 10) {
                        Image(systemName: MobileDeskPlaces.icon(place)).foregroundStyle(.secondary).frame(width: 22)
                        Text(place.name).lineLimit(1)
                        Spacer(minLength: 8)
                        Button("Change") { changingPlace = true }
                            .accessibilityIdentifier("desk-start-change-place")
                    }
                    .accessibilityIdentifier("desk-start-place")
                }
                modelSection
                threadSection
            }
            .tint(.blue)
            .navigationTitle("Start")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(continuing == nil ? "Start" : "Continue", action: begin)
                        .fontWeight(.semibold)
                        .disabled(threads == nil || blocked)
                        .accessibilityIdentifier("desk-start-confirm")
                }
            }
            .task(id: placeKey) { await load() }
            .onChange(of: continuing) { _, _ in Task { await follow() } }
            .sheet(isPresented: $changingPlace) {
                MobileDeskPlacePicker(current: place) { picked in
                    guard !MobileDeskPlaces.same(place, picked) else { return }
                    place = picked
                    changed(picked)
                }
                .environment(store)
            }
        }
        // Tall enough for the sessions to continue and the model, without scrolling.
        .presentationDetents([.large])
    }

    /// "Continue in" each session like this one, then a new session; nothing when there are none.
    @ViewBuilder private var threadSection: some View {
        if threads == nil {
            Section {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Looking for this work in \(place.name)\u{2026}").foregroundStyle(.secondary)
                }
            }
        } else if let threads, !threads.isEmpty {
            Section {
                ForEach(threads) { thread in
                    choice("Continue in \(thread.title)", detail: [thread.task.map { "Its task \u{201C}\($0)\u{201D} goes back to To do" },
                                                                    thread.isRunning ? "Working now; it goes next" : nil, thread.detail].compactMap { $0 }.joined(separator: " \u{00B7} "),
                           isOn: continuing == thread.id, id: "desk-thread-\(thread.id.uuidString)") { continuing = thread.id }
                }
                choice(newTitle, detail: newDetail, isOn: continuing == nil, id: "desk-thread-new") { continuing = nil }
            } header: {
                Text("Already in \(place.name)")
            } footer: {
                if let continued { Text(continueNote(continued)).accessibilityIdentifier("desk-start-continue-note") }
            }
        } else if place.kind == "project" {
            Section { Text(newDetail).font(.footnote).foregroundStyle(.secondary) }
                .accessibilityIdentifier("desk-start-work-thread")
        }
    }

    /// Starting new: in a project, a work thread of its session (plans/work-threads.md).
    private var newTitle: String { place.kind == "project" ? "New work thread for \(place.name)" : "New session" }
    private var newDetail: String {
        place.kind == "project" ? "A fresh thread in \(place.name); its result goes back to the project's session." : "In \(place.name)"
    }

    /// Picked here, and not what the chosen session (or a new one) runs on already.
    private var switching: Bool {
        guard !picks.isEmpty, let options, let base else { return false }
        return !options.sameModel(as: base)
    }

    /// What Continue does: the session's next message, on its model or switched to the one picked.
    private func continueNote(_ thread: Companion.DeskThread) -> String {
        let said = "It goes to that session as its next message"
        guard switching, let options else { return "\(said), on its own model (\(ChatSettingsLabels.chip(base) ?? thread.settings ?? "as it is"))." }
        if thread.isRunning, options.backend != base?.backend {
            return "\(said). It's working now, so its agent can change only once it's done."
        }
        return "\(said), switching it to \(ChatSettingsLabels.chip(options) ?? "the model picked")."
    }

    /// Continuing on another agent waits until the session's reply is done.
    private var blocked: Bool {
        guard let continued, continued.isRunning, switching, let options else { return false }
        return options.backend != base?.backend
    }

    private var modelSection: some View {
        Section {
            if let options {
                CompactModelPicker(options: options, browsing: $browsing) { change in
                    Task { await pick(change) }
                }
                // Effort in one row too, so the sessions below stay in view.
                if options.openModel == nil, let model = options.currentModel, !model.efforts.isEmpty {
                    Picker(selection: Binding(get: { options.effort.isEmpty ? model.defaultEffort ?? "" : options.effort }, set: { effort in
                        Task { await pick(.init(effort: effort)) }
                    })) {
                        ForEach(model.efforts, id: \.self) { Text(ChatSettingsLabels.effort($0)).tag($0) }
                    } label: {
                        Label("Effort", systemImage: "gauge.with.dots.needle.50percent")
                    }
                    .pickerStyle(.menu)
                    .accessibilityIdentifier("desk-start-effort")
                }
            } else if let problem {
                Text(problem).foregroundStyle(.secondary)
            } else {
                HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Loading models\u{2026}").foregroundStyle(.secondary) }
            }
        } header: {
            Text("Model")
        } footer: {
            if options?.openModel != nil { Text("Runs on the PC's graphics card, at medium effort.") }
        }
    }

    private func choice(_ title: String, detail: String, isOn: Bool, id: String, pick: @escaping () -> Void) -> some View {
        Button(action: pick) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).foregroundStyle(.primary).lineLimit(2)
                    if !detail.isEmpty { Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(2) }
                }
                Spacer(minLength: 8)
                if isOn { Image(systemName: "checkmark").foregroundStyle(.tint) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isOn ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier(id)
    }

    /// The place's sessions like this work, and the model; picks start over.
    private func load() async {
        picks = .init(); browsing = nil; options = nil; base = nil; threads = nil; continuing = nil
        // A new session's model while the sessions load; choosing a session follows it.
        async let models: Void = follow()
        // An older Mac offers none: a new session, as before.
        let found = (try? await store.deskThreads(request.id, place: place)) ?? []
        threads = found
        continuing = found.first { $0.match == "clear" }?.id
        await models
    }

    /// The chosen session's own model (or a new session's there): shown, unless one was picked here.
    private func follow() async {
        let target = continuing
        do {
            let own = try await fetch(.init(), chat: target)
            // Chosen again meanwhile: that one's answer counts.
            guard target == continuing else { return }
            base = own
            if picks.isEmpty { options = own }
            problem = nil
        } catch { if target == continuing { problem = error.localizedDescription } }
    }

    /// One change, as New Chat takes it, to what the choice would run on.
    private func pick(_ change: Companion.SettingsRequest) async {
        picks.add(change, backend: options?.backend)
        do { options = try await fetch(picks, chat: continuing); problem = nil } catch { problem = error.localizedDescription }
    }

    private func fetch(_ picks: Companion.SettingsRequest, chat: UUID?) async throws -> Companion.ChatOptions {
        let id = place.id
        return try await store.newChatOptions(picks, studio: place.kind == "studio" ? id : nil, project: place.kind == "project" ? id : nil, chat: chat)
    }

    private func begin() {
        var body = Companion.DeskStartRequest()
        if let renamed = name?.trimmingCharacters(in: .whitespacesAndNewlines), !renamed.isEmpty, renamed != request.text { body.title = renamed }
        // The place shown goes along when it was changed or differs from what the Desk proposed.
        if placeChanged || !MobileDeskPlaces.same(request.proposed, place) { body.place = place }
        if let continued {
            body.continueChat = continued.id
            // Its row said so: the task it carries goes back to To do.
            if continued.task != nil { body.replace = true }
        }
        // Only what was picked: otherwise it starts as a new session there would, or the
        // session continues on its own model. Continuing, the session switches to it.
        if !picks.isEmpty, let options {
            body.agent = options.backend
            if let open = options.openModel { body.openModel = open } else {
                body.model = options.model
                body.effort = options.effort.isEmpty ? nil : options.effort
            }
        }
        dismiss()
        start(body, continued?.title ?? place.name)
    }
}

/// The place chip's list: every Studio and project, with what belongs there.
private struct MobileDeskPlacePicker: View {
    let current: Companion.DeskPlace?
    var allowAuto = false
    var includeLoose = true
    var onAuto: (() -> Void)? = nil
    let pick: (Companion.DeskPlace) -> Void
    @Environment(MobileStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var places: [Companion.DeskPlace]?
    @State private var problem: String?
    @State private var search = ""

    private var groups: [(title: String, places: [Companion.DeskPlace])] {
        let words = search.split(whereSeparator: \.isWhitespace).map(String.init)
        let shown = (places ?? []).filter { place in
            (includeLoose || place.kind != "loose")
                && words.allSatisfy { "\(place.name) \(place.detail ?? "")".localizedStandardContains($0) }
        }
        return [("Studios", "studio"), ("Projects", "project"), ("Other", nil)].compactMap { title, kind in
            let matching = shown.filter { place in kind.map { place.kind == $0 } ?? !["studio", "project"].contains(place.kind) }
            return matching.isEmpty ? nil : (title, matching)
        }
    }

    var body: some View {
        NavigationStack {
            List {
                if allowAuto, search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Section {
                        Button { onAuto?(); dismiss() } label: {
                            HStack(alignment: .firstTextBaseline, spacing: 12) {
                                Image(systemName: "sparkles").foregroundStyle(.secondary).frame(width: 22)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Auto-detect").foregroundStyle(.primary)
                                    Text("Let the Desk suggest a Studio or project").font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 0)
                                if current == nil {
                                    Image(systemName: "checkmark").foregroundStyle(Color.accentColor).accessibilityLabel("Current")
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("desk-place-option-auto")
                    }
                }
                if let problem {
                    Text(problem).foregroundStyle(.secondary)
                } else if places == nil {
                    HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Loading places…").foregroundStyle(.secondary) }
                } else if groups.isEmpty {
                    Text(search.isEmpty ? "No Studios or projects on the Mac yet." : "No places match.").foregroundStyle(.secondary)
                }
                ForEach(groups, id: \.title) { group in
                    Section(group.title) {
                        ForEach(group.places, id: \.self) { place in row(place) }
                    }
                }
            }
            .navigationTitle("Choose a Place")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $search, prompt: "Search places")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
            .task {
                do { places = try await store.deskPlaces() }
                catch { problem = MobileDeskView.describe(error) }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func row(_ place: Companion.DeskPlace) -> some View {
        Button { pick(place); dismiss() } label: {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Image(systemName: MobileDeskPlaces.icon(place)).foregroundStyle(.secondary).frame(width: 22)
                VStack(alignment: .leading, spacing: 2) {
                    Text(place.name).foregroundStyle(.primary)
                    if let detail = place.detail, !detail.isEmpty {
                        Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(3)
                    }
                }
                Spacer(minLength: 0)
                if MobileDeskPlaces.same(current, place) {
                    Image(systemName: "checkmark").foregroundStyle(Color.accentColor).accessibilityLabel("Current")
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("desk-place-option-\(place.name)")
    }
}

// MARK: - Tasks (plans/work-threads.md)

/// The task a card's thread carries, quietly.
private struct DeskTaskLine: View {
    let text: String
    var body: some View {
        Label { Text(text).lineLimit(2) } icon: { Image(systemName: "checklist") }
            .font(.footnote).foregroundStyle(Color.metadata)
    }
}

/// Link a thread (from a To do card): every thread already in the task's place, best matches
/// first; picking one links the task to it. One carrying another task asks first, since that
/// task goes back to To do.
private struct MobileDeskLinkSheet: View {
    let request: Companion.DeskRequest
    let place: Companion.DeskPlace
    let failed: (String) -> Void
    @Environment(MobileStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var threads: [Companion.DeskThread]?
    @State private var confirming: Companion.DeskThread?
    @State private var linking = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text(request.text).lineLimit(3)
                } footer: {
                    Text("Pick the thread doing this. The task moves across the board with it.")
                }
                if let threads {
                    Section("In \(place.name)") {
                        if threads.isEmpty { Text("No threads there yet.").foregroundStyle(.secondary) }
                        ForEach(threads) { thread in
                            Button { pick(thread) } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(thread.title).foregroundStyle(.primary).lineLimit(2)
                                    let detail = [thread.match == "clear" ? "Best match" : thread.match == "possible" ? "Similar work" : nil,
                                                  thread.task.map { "Has a task: \($0)" }, thread.isRunning ? "Working now" : nil].compactMap { $0 }
                                    if !detail.isEmpty { Text(detail.joined(separator: " \u{00B7} ")).font(.caption).foregroundStyle(.secondary).lineLimit(2) }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(linking)
                            .accessibilityIdentifier("desk-link-thread-\(thread.id.uuidString)")
                        }
                    }
                } else {
                    HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Looking in \(place.name)\u{2026}").foregroundStyle(.secondary) }
                }
            }
            .navigationTitle("Link a Thread")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
            .task { threads = (try? await store.deskAllThreads(request.id, place: place)) ?? [] }
            .alert("Link anyway?", isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }), presenting: confirming) { thread in
                Button("Link Anyway") { link(thread, replace: true) }
                Button("Cancel", role: .cancel) { confirming = nil }
            } message: { thread in
                Text("\u{201C}\(thread.title)\u{201D} already carries a task\(thread.task.map { ", \u{201C}\($0)\u{201D}" } ?? ""). Linking this one sends that back to To do.")
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func pick(_ thread: Companion.DeskThread) {
        if thread.task != nil { confirming = thread } else { link(thread, replace: false) }
    }

    private func link(_ thread: Companion.DeskThread, replace: Bool) {
        linking = true
        Task {
            defer { linking = false }
            do {
                _ = try await store.linkDesk(request.id, to: thread.id, replace: replace)
                dismiss()
            } catch where error.localizedDescription.contains("already carries a task") {
                confirming = thread
            } catch {
                dismiss()
                failed(MobileDeskView.describe(error))
            }
        }
    }
}

/// Where a task came from (plans/source-linked-tasks.md): a ClickUp or email badge (a tap opens
/// the link), and in amber what disagrees with the board, with its offers: the change in the
/// source (an agent on the Mac makes it; nothing changes there without this tap) and moving
/// the task to match.
private struct MobileDeskSourceLine: View {
    let id: String
    let origin: Companion.DeskOrigin?
    let check: Companion.DeskOriginCheck?
    var matchLabel: String? = nil
    var match: (() -> Void)? = nil
    var writeBack: (() -> Void)? = nil
    var taps: (@escaping () -> Void) -> () -> Void = { $0 }

    var body: some View {
        if let origin {
            VStack(alignment: .leading, spacing: 8) {
                // Only show the source status pill once an actual status is known (never "Not checked yet").
                HStack(spacing: 8) {
                    if let status = origin.status, !status.isEmpty {
                        Text(origin.statusText)
                            .font(.caption2.weight(.semibold)).lineLimit(1)
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .foregroundStyle(Self.color(origin.statusTone))
                            .background(Self.color(origin.statusTone).opacity(0.16), in: Capsule())
                            .accessibilityLabel("\(origin.sourceName) status: \(origin.statusText)")
                            .accessibilityIdentifier("desk-source-status-\(id)")
                    }
                    Button(action: taps { origin.url.flatMap(URL.init(string:)).map { UIApplication.shared.open($0) } }) {
                        HStack(spacing: 4) {
                            Image(systemName: origin.kind == "email" ? "envelope" : "checklist")
                            Text(origin.linkText).lineLimit(1).truncationMode(.middle)
                            if origin.url != nil { Image(systemName: "arrow.up.right").font(.caption2.weight(.semibold)) }
                        }
                        .font(.caption.weight(.medium))
                        .foregroundStyle(origin.url == nil ? Color.metadata : Color.accentColor)
                    }
                    .buttonStyle(.plain)
                    .disabled(origin.url == nil)
                    .accessibilityLabel("\(origin.sourceName): \(origin.linkText)")
                    .accessibilityHint(origin.url == nil ? "" : "Opens it in \(origin.sourceName)")
                    .accessibilityIdentifier("desk-source-\(id)")
                }
                if let check {
                    Label(check.warning, systemImage: "exclamationmark.triangle.fill")
                        .font(.subheadline.weight(.medium)).foregroundStyle(Color.attention)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("desk-source-warning-\(id)")
                    HStack(spacing: 8) {
                        if let offer = check.writeBack, let writeBack {
                            Button(offer, action: taps(writeBack))
                                .buttonStyle(.bordered).controlSize(.small)
                                .accessibilityHint("Asks an agent on the Mac to do this. Nothing changes until it does; an email is only drafted.")
                                .accessibilityIdentifier("desk-write-back-\(id)")
                        }
                        if check.match == "done", let match, let matchLabel {
                            Button(matchLabel, action: taps(match))
                                .buttonStyle(.bordered).controlSize(.small)
                                .accessibilityIdentifier("desk-source-match-\(id)")
                        }
                    }
                }
            }
        }
    }

    static func color(_ tone: Companion.DeskOriginTone) -> Color {
        switch tone {
        case .done: .green
        case .review: .purple
        case .active: .blue
        case .blocked: .orange
        case .waiting, .unknown: Color.metadata
        }
    }

    /// "ClickUp · In progress · Camp schedule", "Email · New reply from Lauren".
    static func badge(_ origin: Companion.DeskOrigin) -> String {
        var parts = [origin.kind == "email" ? "Email" : "ClickUp"]
        if let status = origin.status, !status.isEmpty {
            let shown = status.prefix(1).uppercased() + status.dropFirst()
            parts.append(origin.kind == "email" && status.lowercased() == "new reply" ? shown + (origin.replyFrom.map { " from " + $0 } ?? "") : shown)
        }
        if let title = origin.title, !title.isEmpty { parts.append(title) }
        return parts.joined(separator: " \u{00B7} ")
    }
}

/// The rubric's answer on a To do card (plans/desk-confidence.md).
private struct MobileDeskConfidenceLine: View {
    let confidence: Companion.DeskConfidence

    var body: some View {
        Label {
            Text(confidence.canRunAlone ? "Can run without you" : "Needs you").fontWeight(.semibold)
                + Text(" \u{00B7} " + confidence.reason)
        } icon: {
            Image(systemName: confidence.canRunAlone ? "checkmark.seal.fill" : "person.fill.questionmark")
                .foregroundStyle(confidence.canRunAlone ? Color.green : Color.attention)
        }
        .font(.footnote)
        .foregroundStyle(Color.metadata)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// On a card whose task started by itself because it scored Yes.
private struct MobileDeskAutoStartedTag: View {
    var body: some View {
        Label("Started automatically", systemImage: "bolt.fill")
            .font(.caption.weight(.medium)).foregroundStyle(Color.metadata)
    }
}

/// A Desk card's title as its accordion header: a tap opens or closes the rest of the card.
/// `mark`: a small purple symbol by the title (a held card waiting for a response).
private struct MobileDeskCardTitle: View {
    let title: String
    let expanded: Bool
    var mark: String? = nil
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(Color.metadata)
                    .rotationEffect(.degrees(expanded ? 90 : 0))
                if let mark { Image(systemName: mark).font(.footnote).foregroundStyle(.purple) }
                // The whole title, on as many lines as it takes: never cut with an ellipsis.
                Text(title).font(.headline).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel((mark != nil ? "Waiting for response: " : "") + title)
        .accessibilityValue(expanded ? "Expanded" : "Collapsed")
        .accessibilityHint(expanded ? "Hides the details" : "Shows the details")
    }
}

private struct MobileDeskHeldCard: View {
    @Environment(MobileStore.self) private var store
    let item: Companion.DeskHeld
    let busy: Bool
    let resume: () -> Void
    var open: (() -> Void)?
    var sync: (() -> Void)? = nil
    /// Switches why it's held: true for waiting for a response.
    var setWaiting: ((Bool) -> Void)? = nil
    var changePlace: (() -> Void)? = nil
    var editGoal: (() -> Void)? = nil
    var markDone: (() -> Void)? = nil
    @AppStorage(Companion.DeskCardExpansion.key) private var openCards = ""
    private var expanded: Bool { Companion.DeskCardExpansion.isOpen(item.id, in: openCards) }
    private var heldSession: Companion.ChatSummary? { item.chatID.flatMap { store.deskSession($0) } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let place = item.place { DeskPlaceTag(name: place) }
            // An accordion: the title (and that it's waiting for a response) and the buttons.
            MobileDeskCardTitle(title: item.text, expanded: expanded, mark: item.isWaitingForResponse ? "ellipsis.bubble" : nil,
                                toggle: { openCards = Companion.DeskCardExpansion.toggled(item.id, in: openCards) })
                .accessibilityIdentifier("desk-held-toggle-" + item.id.uuidString)
            // Its session as its own card (Shelby, 2026-12-08); a tap takes it off hold and opens
            // it, as Open did (Shelby, 2026-11-23).
            if let session = heldSession {
                ChatCard(chat: session, embedded: true, identifier: "desk-resume-" + item.id.uuidString) { resume(); open?() }
                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.primary.opacity(0.05)))
                    .accessibilityHint("Takes it off hold and opens its session")
            }
            if expanded {
            HStack {
                Label(item.label, systemImage: item.isWaitingForResponse ? "ellipsis.bubble" : "pause.circle")
                    .font(.subheadline.weight(item.isWaitingForResponse ? .semibold : .regular))
                    .foregroundStyle(item.isWaitingForResponse ? Color.purple : Color.metadata)
                    .accessibilityIdentifier("desk-held-label-" + item.id.uuidString)
                Spacer(minLength: 4)
            }
            Text("Held " + MobileDeskView.ago(item.heldAt)).font(.footnote).foregroundStyle(Color.metadata)
            if let goal = item.goal, !goal.isEmpty {
                MobileDeskGoalLine(goal: goal, edit: editGoal)
                    .accessibilityIdentifier("desk-goal-\(item.id.uuidString)")
            }
            if let note = item.note { Text(note).font(.footnote).foregroundStyle(Color.metadata).lineLimit(3) }
            }
            HStack(spacing: 6) {
                // One button: Open takes it off hold and opens its session (Shelby, 2026-11-23);
                // with the session's card above, the card does it.
                if heldSession == nil {
                    Button("Open") { resume(); open?() }.buttonStyle(.bordered)
                        .accessibilityHint("Takes it off hold and opens its session")
                        .accessibilityIdentifier("desk-resume-" + item.id.uuidString)
                }
                if let sync {
                    Button(action: sync) { Label("Sync", systemImage: "arrow.triangle.2.circlepath") }
                        .buttonStyle(.bordered)
                        .accessibilityLabel("Sync updates")
                        .accessibilityHint("Check email and ClickUp for updates just for this task")
                        .accessibilityIdentifier("desk-held-sync-" + item.id.uuidString)
                }
            }
            .controlSize(.small)
            .font(.subheadline.weight(.medium))
        }
        .deskCard()
        .contextMenu {
            if let editGoal { Button(item.goal == nil ? "Set Goal…" : "Edit Goal…", systemImage: "target", action: editGoal) }
            if let sync { Button("Sync Updates", systemImage: "arrow.triangle.2.circlepath", action: sync) }
            Button("Resume Without Opening", systemImage: "play.circle", action: resume)
            if let setWaiting {
                if item.isWaitingForResponse { Button("Just On Hold", systemImage: "pause.circle") { setWaiting(false) } }
                else { Button("Waiting for Response", systemImage: "ellipsis.bubble") { setWaiting(true) } }
            }
            if let changePlace {
                Divider()
                Button("Tag Studio or Project", systemImage: "tag", action: changePlace)
            }
            if let markDone {
                Button("Mark Done", systemImage: "checkmark.circle", action: markDone)
            }
        }
        .disabled(busy)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("desk-held-" + item.id.uuidString)
    }
}


/// Combined goal badge shown on Desk cards (what Shelby and the agent are aiming for together).
private struct MobileDeskGoalLine: View {
    let goal: String
    var quiet = false
    var edit: (() -> Void)? = nil

    var body: some View {
        let content = HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "target")
                .font(.caption.weight(.semibold))
                .foregroundStyle(quiet ? Color.metadata : Color.accentColor)
            Text("Goal: \(goal)")
                .font(.footnote)
                .foregroundStyle(quiet ? Color.metadata : Color.primary.opacity(0.9))
                .lineLimit(3)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(quiet ? Color.primary.opacity(0.03) : Color.accentColor.opacity(0.1))
        )
        if let edit {
            Button(action: edit) { content }
                .buttonStyle(.plain)
                .accessibilityLabel("Goal: \(goal)")
                .accessibilityHint("Edits the combined goal for this task")
        } else {
            content
        }
    }
}

/// Sheet for setting or updating a Desk task's combined goal on iPhone and iPad.
private struct MobileDeskGoalSheet: View {
    let title: String
    let initial: String
    let save: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("What does done look like together?", text: $text, axis: .vertical)
                        .lineLimit(3...8)
                        .focused($focused)
                        .accessibilityIdentifier("desk-goal-editor")
                } header: {
                    Text(title).lineLimit(2)
                } footer: {
                    Text("Your combined goal for this task (not an autonomous agent prompt). Shown on its Desk card across Mac and phone.")
                }
                if !initial.isEmpty {
                    Section {
                        Button("Clear Goal", role: .destructive) {
                            save("")
                            dismiss()
                        }
                        .accessibilityIdentifier("desk-goal-clear")
                    }
                }
            }
            .navigationTitle("Combined Goal")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save(text); dismiss() }
                        .fontWeight(.semibold)
                        .accessibilityIdentifier("desk-goal-save")
                }
            }
            .onAppear { text = initial; focused = true }
        }
        .presentationDetents([.medium, .large])
    }
}

/// A card's swipe. On iOS 18 and later it's a UIKit pan that only begins for a sideways move,
/// so an up-and-down drag anywhere on a card scrolls the Desk (Shelby, November 24: spots on
/// the cards wouldn't scroll, where the SwiftUI drag took the touch from the list).
private struct SwipeRecognizer<G: Gesture>: ViewModifier {
    let drag: G
    let moved: (CGFloat) -> Void
    let finished: (CGFloat, CGFloat) -> Void

    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content.gesture(SidewaysPan(moved: moved, finished: finished))
        } else {
            content.simultaneousGesture(drag)
        }
    }
}

@available(iOS 18.0, *)
private struct SidewaysPan: UIGestureRecognizerRepresentable {
    let moved: (CGFloat) -> Void
    let finished: (CGFloat, CGFloat) -> Void

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        pan.delegate = context.coordinator
        return pan
    }

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func handleUIGestureRecognizerAction(_ pan: UIPanGestureRecognizer, context: Context) {
        let dx = pan.translation(in: pan.view).x
        switch pan.state {
        case .began, .changed: moved(dx)
        case .ended, .cancelled, .failed: finished(dx, dx + pan.velocity(in: pan.view).x * 0.25)
        default: break
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        /// Only a sideways move is a swipe; anything else is left to the list's scrolling.
        func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
            guard let pan = recognizer as? UIPanGestureRecognizer else { return false }
            let velocity = pan.velocity(in: pan.view)
            return abs(velocity.x) > abs(velocity.y) * 1.2
        }
    }
}

// MARK: - Desk Agents (Mobile)

private struct MobileDeskAgentMetaLine: View {
    let name: String
    let note: String?
    let at: Date?

    var body: some View {
        let parts = [name, note.flatMap { $0.isEmpty ? nil : $0 }, at.map { MobileDeskView.ago($0) }].compactMap { $0 }
        Label(parts.joined(separator: " \u{00B7} "), systemImage: "person.crop.circle")
            .font(.caption2)
            .foregroundStyle(Color.metadata)
            .lineLimit(2)
    }
}

private struct MobileDeskSuggestDoneBanner: View {
    let reason: String
    let markDone: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "checkmark.seal.fill").foregroundStyle(.green)
            Text(reason).font(.caption).foregroundStyle(.primary).lineLimit(2)
            Spacer(minLength: 4)
            Button("Mark Done", action: markDone)
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
                .tint(.green)
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.green.opacity(0.12)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.green.opacity(0.35), lineWidth: 1))
    }
}

private struct MobileDeskAgentsSheet: View {
    @Environment(MobileStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let agents: [Companion.DeskAgent]
    let places: [Companion.DeskPlace]
    let runningIDs: Set<UUID>
    let onRun: (UUID) -> Void
    let onOpenChat: (UUID) -> Void
    let onError: (String) -> Void

    @State private var adding = false
    @State private var editing: Companion.DeskAgent?
    @State private var migrating = false

    var body: some View {
        NavigationStack {
            List {
                if agents.isEmpty {
                    Section {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("No Desk Agents yet").font(.headline)
                            Text("Create an Agent for a Studio (like USA Archery or PlayCase), a project, or General work. Each keeps its own chat, memory, and automations.")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 4)
                        Button {
                            migrating = true
                            Task { @MainActor in
                                defer { migrating = false }
                                do { _ = try await store.migrateDeskUSAA() }
                                catch { onError(error.localizedDescription) }
                            }
                        } label: {
                            Label(migrating ? "Migrating USAA Updates…" : "Migrate USAA Updates", systemImage: "sparkles")
                        }
                        .disabled(migrating)
                    }
                } else {
                    ForEach(agents) { agent in
                        let running = agent.isRunning == true || runningIDs.contains(agent.id)
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                MobileAgentAvatar(agent: agent, size: 32)
                                Text(agent.name).font(.headline)
                                Spacer()
                                Text(agent.scopeLabel)
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 7).padding(.vertical, 2)
                                    .background(Capsule().fill(Color.primary.opacity(0.08)))
                            }
                            let status = [
                                agent.lastCheckedAt.map { "Checked \(MobileDeskView.ago($0))" },
                                agent.lastSummary,
                                "\(agent.automationCount ?? 0) automation\((agent.automationCount ?? 0) == 1 ? "" : "s")"
                            ].compactMap { $0 }.joined(separator: " \u{00B7} ")
                            Text(status).font(.caption).foregroundStyle(.secondary)
                            HStack(spacing: 8) {
                                Button { onRun(agent.id) } label: {
                                    if running { ProgressView().controlSize(.mini) }
                                    else { Label("Check now", systemImage: "arrow.clockwise") }
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .disabled(running)
                                Button("Chat") { onOpenChat(agent.sessionID) }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.small)
                                Spacer()
                                Button { editing = agent } label: { Image(systemName: "slider.horizontal.3") }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
            }
            .navigationTitle("Desk Agents")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { adding = true } label: { Image(systemName: "plus") }
                }
            }
            .sheet(isPresented: $adding) {
                MobileDeskAgentEditorSheet(existing: nil, initialPlace: nil, places: places, onError: onError)
                    .environment(store)
            }
            .sheet(item: $editing) { agent in
                MobileDeskAgentEditorSheet(existing: agent, initialPlace: nil, places: places, onError: onError)
                    .environment(store)
            }
        }
    }
}

struct MobileDeskAgentEditorSheet: View {
    @Environment(MobileStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let existing: Companion.DeskAgent?
    let initialPlace: Companion.DeskPlace?
    let places: [Companion.DeskPlace]
    let onError: (String) -> Void

    @State private var name = ""
    @State private var scopeChoice = "general"
    @State private var backend = ""
    @State private var instructions = ""
    @State private var enabled = true
    @State private var watchers: [Companion.DeskAgentWatcher] = []
    @State private var editingWatcher: Companion.DeskAgentWatcher?
    @State private var saving = false
    @State private var avatarPick: PhotosPickerItem?
    @State private var avatarImage: UIImage?
    @State private var pendingAvatarData: Data?
    @State private var pendingRemoveAvatar = false

    private var studioPlaces: [Companion.DeskPlace] { places.filter { $0.kind == "studio" && $0.id != nil } }
    private var projectPlaces: [Companion.DeskPlace] { places.filter { $0.kind == "project" } }

    var body: some View {
        NavigationStack {
            Form {
                Section("Profile Picture") {
                    HStack(spacing: 14) {
                        ZStack {
                            if let avatarImage {
                                Image(uiImage: avatarImage)
                                    .resizable()
                                    .aspectRatio(contentMode: .fill)
                            } else {
                                Circle().fill(Color.accentColor.opacity(0.14))
                                Image(systemName: "person.crop.circle")
                                    .font(.system(size: 26))
                                    .foregroundStyle(Color.accentColor)
                            }
                        }
                        .frame(width: 56, height: 56)
                        .clipShape(Circle())
                        .overlay(Circle().strokeBorder(Color.primary.opacity(0.14), lineWidth: 1))

                        HStack(spacing: 10) {
                            PhotosPicker(selection: $avatarPick, matching: .images) {
                                Text(avatarImage == nil ? "Choose Photo" : "Change Photo")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)

                            if avatarImage != nil {
                                Button("Remove", role: .destructive) {
                                    avatarImage = nil
                                    pendingAvatarData = nil
                                    pendingRemoveAvatar = true
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }
                    }
                    .padding(.vertical, 2)
                }
                Section("Identity") {
                    TextField("Agent name", text: $name)
                    Picker("Scope", selection: $scopeChoice) {
                        Text("General (all scopes)").tag("general")
                        ForEach(studioPlaces) { place in
                            if let id = place.id?.uuidString {
                                Text("Studio: \(place.name)").tag("studio:\(id)")
                            }
                        }
                        ForEach(projectPlaces) { place in
                            Text("Project: \(place.name)").tag("projectName:\(place.name)")
                        }
                    }
                    Picker("Model", selection: $backend) {
                        Text("Default").tag("")
                        Text("Claude").tag("claude")
                        Text("Codex").tag("codex")
                        Text("Gemini").tag("gemini")
                    }
                    if existing != nil {
                        Toggle("Enabled", isOn: $enabled)
                    }
                }
                Section("Watchers") {
                    if watchers.isEmpty {
                        Text("No watchers yet. Add one so this Agent watches for new emails and asks you what to do.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach($watchers) { $watcher in
                            HStack(spacing: 10) {
                                Toggle("", isOn: $watcher.enabled)
                                    .labelsHidden()
                                Button {
                                    editingWatcher = watcher
                                } label: {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(watcher.name)
                                            .font(.subheadline.weight(.medium))
                                            .foregroundStyle(.primary)
                                        Text(watcher.summaryLine)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                        if let problem = watcher.lastProblem, !problem.isEmpty {
                                            Text(problem)
                                                .font(.caption2)
                                                .foregroundStyle(.orange)
                                                .lineLimit(2)
                                        }
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .buttonStyle(.plain)
                                if let existing {
                                    Button("Check") {
                                        let wid = watcher.id
                                        Task { @MainActor in
                                            do { _ = try await store.checkDeskAgentWatchers(existing.id, watcherID: wid) }
                                            catch { onError(error.localizedDescription) }
                                        }
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.mini)
                                }
                            }
                            .swipeActions(edge: .trailing) {
                                Button(role: .destructive) {
                                    let wid = watcher.id
                                    watchers.removeAll { $0.id == wid }
                                } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                            }
                        }
                    }
                    Button {
                        let fresh = Companion.DeskAgentWatcher.defaultOutlookEmail(
                            name: watchers.isEmpty ? "Email Watcher" : "Email Watcher \(watchers.count + 1)"
                        )
                        watchers.append(fresh)
                        editingWatcher = fresh
                    } label: {
                        Label("Add Watcher", systemImage: "plus")
                    }
                }
                Section("Standing Instructions") {
                    TextEditor(text: $instructions)
                        .frame(minHeight: 120)
                }
                if let existing {
                    Section {
                        Button("Remove Agent", role: .destructive) {
                            Task { @MainActor in
                                do { _ = try await store.deleteDeskAgent(existing.id); dismiss() }
                                catch { onError(error.localizedDescription) }
                            }
                        }
                    }
                }
            }
            .navigationTitle(existing == nil ? "New Agent" : "Edit Agent")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(saving ? "Saving…" : "Save") { save() }
                        .disabled(saving || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .onAppear {
                if let existing {
                    name = existing.name
                    if existing.scopeKind == "studio", let sid = existing.scopeID { scopeChoice = "studio:\(sid)" }
                    else if existing.scopeKind == "project" { scopeChoice = "projectName:\(existing.scopeLabel)" }
                    else { scopeChoice = "general" }
                    backend = existing.backend ?? ""
                    instructions = existing.instructions ?? ""
                    enabled = existing.enabled
                    watchers = existing.watchers ?? []
                } else if let initialPlace {
                    name = "\(initialPlace.name) Agent"
                    if initialPlace.kind == "studio", let sid = initialPlace.id?.uuidString { scopeChoice = "studio:\(sid)" }
                    else if initialPlace.kind == "project" { scopeChoice = "projectName:\(initialPlace.name)" }
                }
            }
            .task(id: existing?.avatarUpdatedAt) {
                guard let existing, avatarImage == nil, !pendingRemoveAvatar else { return }
                avatarImage = await store.deskAgentAvatar(existing.id, updatedAt: existing.avatarUpdatedAt)
            }
            .onChange(of: avatarPick) { _, item in
                guard let item else { return }
                Task { @MainActor in
                    defer { avatarPick = nil }
                    guard let raw = try? await item.loadTransferable(type: Data.self),
                          let image = UIImage(data: raw),
                          let png = image.pngData() ?? image.jpegData(compressionQuality: 0.9) else { return }
                    avatarImage = image
                    pendingAvatarData = png
                    pendingRemoveAvatar = false
                }
            }
            .sheet(item: $editingWatcher) { draft in
                MobileDeskAgentWatcherEditorSheet(watcher: draft) { updated in
                    if let idx = watchers.firstIndex(where: { $0.id == updated.id }) {
                        watchers[idx] = updated
                    } else {
                        watchers.append(updated)
                    }
                }
            }
        }
    }

    private func save() {
        saving = true
        let (kind, scopeID, label): (String, String?, String)
        if scopeChoice.hasPrefix("studio:") {
            let sid = String(scopeChoice.dropFirst("studio:".count))
            kind = "studio"; scopeID = sid
            label = studioPlaces.first { $0.id?.uuidString == sid }?.name ?? name
        } else if scopeChoice.hasPrefix("projectName:") {
            let pname = String(scopeChoice.dropFirst("projectName:".count))
            kind = "project"; scopeID = nil; label = pname
        } else {
            kind = "general"; scopeID = nil; label = "General"
        }
        Task { @MainActor in
            defer { saving = false }
            do {
                let targetID: UUID?
                if let existing {
                    _ = try await store.updateDeskAgent(existing.id, .init(
                        name: name, scopeKind: kind, scopeID: scopeID, scopeLabel: label,
                        backend: backend, enabled: enabled, instructions: instructions, watchers: watchers
                    ))
                    targetID = existing.id
                } else {
                    let beforeIDs = Set((store.latestDesk?.agents ?? []).map(\.id))
                    let updated = try await store.createDeskAgent(.init(
                        name: name, scopeKind: kind, scopeID: scopeID, scopeLabel: label,
                        backend: backend.isEmpty ? nil : backend,
                        instructions: instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : instructions,
                        watchers: watchers.isEmpty ? nil : watchers
                    ))
                    targetID = (updated.agents ?? []).first(where: { !beforeIDs.contains($0.id) })?.id
                }
                if let targetID {
                    if let data = pendingAvatarData {
                        _ = try await store.setDeskAgentAvatar(targetID, data: data)
                    } else if pendingRemoveAvatar {
                        _ = try await store.deleteDeskAgentAvatar(targetID)
                    }
                }
                dismiss()
            } catch {
                onError(error.localizedDescription)
            }
        }
    }
}

private struct MobileDeskAgentWatcherEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State var watcher: Companion.DeskAgentWatcher
    let onSave: (Companion.DeskAgentWatcher) -> Void

    @State private var useActiveHours = false
    @State private var startHour = 8
    @State private var endHour = 18
    @State private var vipText = ""
    @State private var ignoreText = ""
    @State private var keywordsText = ""

    private static let intervalChoices = [1, 3, 5, 10, 15, 30, 60]

    var body: some View {
        NavigationStack {
            Form {
                Section("Source") {
                    TextField("Name", text: $watcher.name)
                    Toggle("Enabled", isOn: $watcher.enabled)
                    Picker("Source", selection: $watcher.kind) {
                        Text("Agent Browser (Outlook / Gmail)").tag("agentBrowserEmail")
                        Text("Apple Mail (local index)").tag("appleMail")
                    }
                    if watcher.kind == "agentBrowserEmail" {
                        TextField("Inbox URL", text: $watcher.url)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                        HStack(spacing: 8) {
                            Button("Outlook Web") { watcher.url = "https://outlook.cloud.microsoft/mail/inbox" }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                            Button("Gmail") { watcher.url = "https://mail.google.com/mail/u/0/#inbox" }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                        }
                    } else if watcher.kind == "appleMail" {
                        TextField("Account domain", text: $watcher.account)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                    Picker("Delivery", selection: $watcher.mode) {
                        Text("Ask me in chat").tag("askInChat")
                        Text("Quiet triage to Desk").tag("quietTriage")
                    }
                }

                Section("Schedule") {
                    Picker("Check every", selection: $watcher.intervalMinutes) {
                        ForEach(Self.intervalChoices, id: \.self) { mins in
                            Text(mins == 1 ? "1 minute" : "\(mins) minutes").tag(mins)
                        }
                    }
                    Toggle("Weekdays only", isOn: $watcher.weekdaysOnly)
                    Toggle("Restrict active hours", isOn: $useActiveHours)
                    if useActiveHours {
                        Picker("From", selection: $startHour) {
                            ForEach(0..<24, id: \.self) { h in Text(Self.hourLabel(h)).tag(h) }
                        }
                        Picker("To", selection: $endHour) {
                            ForEach(0..<24, id: \.self) { h in Text(Self.hourLabel(h)).tag(h) }
                        }
                    }
                }

                Section {
                    Toggle("Smart filter", isOn: $watcher.smartFilter)
                    Toggle("Unread emails only", isOn: $watcher.unreadOnly)
                    TextField("Always flag (VIP senders)", text: $vipText)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("Always ignore (senders / domains)", text: $ignoreText)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("Only include keywords", text: $keywordsText)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextEditor(text: $watcher.filterPrompt)
                        .frame(minHeight: 72)
                } header: {
                    Text("Smart Filtering")
                } footer: {
                    Text("Skips newsletters, receipts, calendar replies, and automated alerts before messaging you. Add plain-English instructions above.")
                }
            }
            .navigationTitle("Configure Watcher")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { save() }
                        .disabled(watcher.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .onAppear {
                if let s = watcher.activeStartHour, let e = watcher.activeEndHour {
                    useActiveHours = true; startHour = s; endHour = e
                }
                vipText = watcher.vipSenders.joined(separator: ", ")
                ignoreText = watcher.ignoreSenders.joined(separator: ", ")
                keywordsText = watcher.includeKeywords.joined(separator: ", ")
            }
        }
    }

    private func save() {
        var out = watcher
        if useActiveHours {
            out.activeStartHour = startHour
            out.activeEndHour = endHour
        } else {
            out.activeStartHour = nil
            out.activeEndHour = nil
        }
        out.vipSenders = Self.parseCSV(vipText)
        out.ignoreSenders = Self.parseCSV(ignoreText)
        out.includeKeywords = Self.parseCSV(keywordsText)
        onSave(out)
        dismiss()
    }

    private static func parseCSV(_ raw: String) -> [String] {
        raw.split(whereSeparator: { $0 == "," || $0 == "\n" })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private static func hourLabel(_ hour: Int) -> String {
        if hour == 0 { return "12 AM" }
        if hour < 12 { return "\(hour) AM" }
        if hour == 12 { return "12 PM" }
        return "\(hour - 12) PM"
    }
}


/// Circular profile picture for a Desk Agent on mobile, cached in MobileImageCache
/// and falling back to its tinted scope icon when unset.
struct MobileAgentAvatar: View {
    @Environment(MobileStore.self) private var store
    let agent: Companion.DeskAgent
    var size: CGFloat = 36

    @State private var image: UIImage?

    private var iconName: String {
        agent.scopeKind == "studio" ? "paintpalette" : agent.scopeKind == "project" ? "folder" : "tray"
    }

    private var cacheKey: String {
        MobileStore.agentAvatarCacheKey(id: agent.id, updatedAt: agent.avatarUpdatedAt)
    }

    var body: some View {
        let shown = image ?? (agent.avatarUpdatedAt != nil ? MobileImageCache.shared.memoryImage(cacheKey) : nil)
        ZStack {
            if let shown {
                Image(uiImage: shown)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                Circle()
                    .fill((agent.enabled ? Color.accentColor : Color.secondary).opacity(0.14))
                Image(systemName: iconName)
                    .font(.system(size: size * 0.44, weight: .semibold))
                    .foregroundStyle(agent.enabled ? Color.accentColor : Color.secondary)
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .overlay(Circle().strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.75))
        .accessibilityHidden(true)
        .task(id: cacheKey) {
            guard agent.avatarUpdatedAt != nil else {
                image = nil
                return
            }
            image = await store.deskAgentAvatar(agent.id, updatedAt: agent.avatarUpdatedAt)
        }
    }
}

/// Top-level mobile Agents list: scoped Agents kept separate from Projects, Studios, and Chats.
/// Tapping any Agent opens its live conversation in the surrounding ChatListView detail pane.
struct MobileAgentsList: View {
    @Environment(MobileStore.self) private var store
    let query: String
    let selectedID: UUID?
    let listSearchField: AnyView?
    let agentChats: [Companion.ChatSummary]
    @Binding var adding: Bool
    var onOpenDesk: ((Companion.DeskTagFilter) -> Void)? = nil
    let open: (Companion.ChatSummary) -> Void
    let openByID: (UUID) -> Void

    private struct DeskCounts {
        let needsYou: Int
        let todo: Int
        let working: Int
        let onHold: Int
        let ready: Int

        var attention: Int { needsYou + todo }
        var openTotal: Int { needsYou + todo + working + onHold + ready }

        var summary: String {
            var parts: [String] = []
            if needsYou > 0 { parts.append("\(needsYou) needs you") }
            if todo > 0 { parts.append("\(todo) to do") }
            if working > 0 { parts.append("\(working) working") }
            if onHold > 0 { parts.append("\(onHold) on hold") }
            if ready > 0 { parts.append("\(ready) review") }
            return parts.isEmpty ? "All clear" : parts.joined(separator: " \u{00B7} ")
        }
    }

    private func deskFilter(for agent: Companion.DeskAgent) -> Companion.DeskTagFilter {
        if agent.scopeKind == "studio" || agent.scopeKind == "project" {
            return .place(agent.scopeLabel)
        }
        return .all
    }

    private func deskCounts(for filter: Companion.DeskTagFilter) -> DeskCounts {
        guard let desk = store.latestDesk else {
            return DeskCounts(needsYou: 0, todo: 0, working: 0, onHold: 0, ready: 0)
        }
        return DeskCounts(
            needsYou: desk.needsYou.filter { filter.matches($0.place) }.count,
            todo: desk.incoming.filter { filter.matches($0.proposed) }.count,
            working: desk.working.filter { filter.matches($0.place) }.count,
            onHold: (desk.onHold ?? []).filter { filter.matches($0.place) }.count,
            ready: (desk.ready ?? []).filter { filter.matches($0.place) }.count
        )
    }

    @State private var cachedPlaces: [Companion.DeskPlace] = []
    @State private var editing: Companion.DeskAgent?
    @State private var viewingMemoryFor: Companion.DeskAgent?
    @State private var runningIDs: Set<UUID> = []
    @State private var migrating = false
    @State private var actionProblem: String?

    private var agents: [Companion.DeskAgent] {
        store.latestDesk?.agents ?? []
    }

    private var needle: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var filteredAgents: [Companion.DeskAgent] {
        guard !needle.isEmpty else { return agents }
        return agents.filter { agent in
            let summaryTitle = agentChats.first(where: { $0.id == agent.sessionID })?.title ?? ""
            return agent.name.localizedCaseInsensitiveContains(needle)
                || agent.scopeLabel.localizedCaseInsensitiveContains(needle)
                || (agent.lastSummary?.localizedCaseInsensitiveContains(needle) ?? false)
                || summaryTitle.localizedCaseInsensitiveContains(needle)
        }
    }

    private var fallbackChats: [Companion.ChatSummary] {
        let known = Set(agents.map(\.sessionID))
        return agentChats.filter { chat in
            guard !known.contains(chat.id) else { return false }
            guard !needle.isEmpty else { return true }
            return chat.title.localizedCaseInsensitiveContains(needle)
        }
    }

    private var scopeColors: [String: Color] {
        DeskScopeColor.assign(agents.map(\.scopeLabel))
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                if let listSearchField {
                    listSearchField
                }
                if let problem = store.problem {
                    MobileProblemCard(problem, updated: store.chatsUpdatedAt) {
                        await store.loadChats(force: true)
                        _ = try? await store.desk()
                    }
                }
                if filteredAgents.isEmpty && fallbackChats.isEmpty {
                    emptyView
                } else {
                    ForEach(filteredAgents) { agent in
                        agentCard(agent)
                    }
                    ForEach(fallbackChats) { chat in
                        fallbackChatCard(chat)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(uiColor: .systemGroupedBackground))
        .environment(\.deskScopeColors, scopeColors)
        .accessibilityIdentifier("agents-page")
        .task {
            _ = try? await store.desk()
            if cachedPlaces.isEmpty, let places = try? await store.deskPlaces() {
                cachedPlaces = places
            }
        }
        .refreshable {
            await store.loadChats(force: true)
            _ = try? await store.desk()
            if let places = try? await store.deskPlaces() { cachedPlaces = places }
        }
        .sheet(isPresented: $adding) {
            MobileDeskAgentEditorSheet(existing: nil, initialPlace: nil, places: cachedPlaces) { actionProblem = $0 }
                .environment(store)
        }
        .sheet(item: $editing) { agent in
            MobileDeskAgentEditorSheet(existing: agent, initialPlace: nil, places: cachedPlaces) { actionProblem = $0 }
                .environment(store)
        }
        .sheet(item: $viewingMemoryFor) { agent in
            MobileAgentMemorySheet(agent: agent)
                .environment(store)
        }
        .alert("Couldn't Update Agent", isPresented: Binding(get: { actionProblem != nil }, set: { if !$0 { actionProblem = nil } })) {
            Button("OK", role: .cancel) { actionProblem = nil }
        } message: { Text(actionProblem ?? "") }
    }

    @ViewBuilder
    private var emptyView: some View {
        if !needle.isEmpty {
            ContentUnavailableView.search(text: query)
                .padding(.top, 24)
        } else {
            VStack(alignment: .leading, spacing: 12) {
                ContentUnavailableView {
                    Label("No Agents yet", systemImage: "person.2")
                } description: {
                    Text("Create a scoped Agent for a Studio, a project, or General work. Each keeps its own chat, memory, and automations.")
                } actions: {
                    Button { adding = true } label: { Label("New Agent", systemImage: "plus") }
                        .buttonStyle(.borderedProminent)
                }
                Button {
                    migrating = true
                    Task { @MainActor in
                        defer { migrating = false }
                        do { _ = try await store.migrateDeskUSAA() }
                        catch { actionProblem = error.localizedDescription }
                    }
                } label: {
                    Label(migrating ? "Migrating USAA Updates…" : "Migrate USAA Updates", systemImage: "sparkles")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(migrating)
            }
            .padding(.top, 16)
        }
    }

    private func agentCard(_ agent: Companion.DeskAgent) -> some View {
        let summary = agentChats.first(where: { $0.id == agent.sessionID })
        let isSelected = selectedID == agent.sessionID
        let running = agent.isRunning == true || runningIDs.contains(agent.id) || summary?.isRunning == true
        let waiting = summary?.isWaitingOnYou == true
        let scopeFilter = deskFilter(for: agent)
        let scopeCounts = deskCounts(for: scopeFilter)
        let scopeTint = scopeColors[agent.scopeLabel.lowercased()] ?? Color.accentColor
        let deskTint = scopeCounts.needsYou > 0 ? Color.orange : scopeTint
        let showScopeSubtitle = !agent.scopeLabel.isEmpty
            && agent.scopeLabel.caseInsensitiveCompare(agent.name) != .orderedSame

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Button {
                    if let summary { open(summary) } else { openByID(agent.sessionID) }
                } label: {
                    HStack(spacing: 12) {
                        MobileAgentAvatar(agent: agent, size: 44)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(agent.name)
                                .font(.headline)
                                .foregroundStyle(.primary)
                                .lineLimit(2)
                            if showScopeSubtitle || !agent.enabled || waiting || running {
                                HStack(spacing: 6) {
                                    if showScopeSubtitle {
                                        Text(agent.scopeLabel)
                                            .font(.caption.weight(.medium))
                                            .foregroundStyle(scopeTint)
                                            .lineLimit(1)
                                    }
                                    if !agent.enabled {
                                        Text("Paused")
                                            .font(.caption2.weight(.medium))
                                            .foregroundStyle(.orange)
                                    }
                                    if waiting {
                                        Label("Needs you", systemImage: "exclamationmark.circle.fill")
                                            .font(.caption2.weight(.semibold))
                                            .foregroundStyle(.orange)
                                    } else if running {
                                        ProgressView().controlSize(.mini)
                                    }
                                }
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Menu {
                    Button { viewingMemoryFor = agent } label: {
                        Label("Memory", systemImage: "brain")
                    }
                    Button {
                        runningIDs.insert(agent.id)
                        Task { @MainActor in
                            defer { runningIDs.remove(agent.id) }
                            do { _ = try await store.runDeskAgent(agent.id) }
                            catch { actionProblem = error.localizedDescription }
                        }
                    } label: {
                        Label("Check now", systemImage: "arrow.clockwise")
                    }
                    .disabled(running)
                    Button { editing = agent } label: {
                        Label("Edit", systemImage: "slider.horizontal.3")
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 32, height: 32)
                        .background(Circle().fill(Color.primary.opacity(0.06)))
                        .contentShape(Circle())
                }
                .accessibilityLabel("More actions for \(agent.name)")
                .accessibilityIdentifier("agent-menu-\(agent.id.uuidString)")
            }

            if let onOpenDesk {
                Button { onOpenDesk(scopeFilter) } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "lamp.desk")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(deskTint)
                        Text(scopeCounts.openTotal > 0 ? scopeCounts.summary : "Desk")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(scopeCounts.needsYou > 0 ? Color.orange : .primary)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(deskTint.opacity(0.12))
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(scopeCounts.openTotal > 0 ? "Open \(agent.scopeLabel) Desk, \(scopeCounts.summary)" : "Open \(agent.scopeLabel) Desk")
                .accessibilityIdentifier("agent-desk-\(agent.id.uuidString)")
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(isSelected ? Color.accentColor.opacity(0.14) : Color(uiColor: .secondarySystemGroupedBackground))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(waiting ? Color.orange.opacity(0.6) : isSelected ? Color.accentColor.opacity(0.55) : Color.primary.opacity(0.08), lineWidth: waiting || isSelected ? 1.5 : 1)
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("agent-card-\(agent.id.uuidString)")
    }

    private func fallbackChatCard(_ chat: Companion.ChatSummary) -> some View {
        let isSelected = selectedID == chat.id
        return Button { open(chat) } label: {
            HStack(spacing: 10) {
                Image(systemName: "person.2")
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text(chat.title).font(.headline).foregroundStyle(.primary).lineLimit(2)
                    if let sub = chat.subtitle, !sub.isEmpty {
                        Text(sub).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
                if chat.isRunning { ProgressView().controlSize(.mini) }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(isSelected ? Color.accentColor.opacity(0.14) : Color(uiColor: .secondarySystemGroupedBackground))
            )
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("agent-chat-\(chat.id.uuidString)")
    }
}

/// Viewer and editor for an Agent's memory files on iPhone/iPad/Duo (`projects.md`, `instructions.md`, `index.md`, `reported.md`, and notes).
private struct MobileAgentMemorySheet: View {
    @Environment(MobileStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let agent: Companion.DeskAgent

    @State private var memory: Companion.DeskAgentMemory?
    @State private var selectedPath: String?
    @State private var editing = false
    @State private var draft = ""
    @State private var loading = false
    @State private var saving = false
    @State private var problem: String?

    private var selectedFile: Companion.DeskAgentMemoryFile? {
        guard let files = memory?.files else { return nil }
        if let selectedPath, let match = files.first(where: { $0.path == selectedPath }) { return match }
        return files.first
    }

    private func label(for path: String) -> String {
        switch path {
        case "projects.md": "Projects"
        case "instructions.md": "Instructions"
        case "index.md": "Index"
        case "reported.md": "Reported"
        default: path
        }
    }

    @ViewBuilder
    private var fileBar: some View {
        if let files = memory?.files, !files.isEmpty {
            ScrollView(.horizontal) {
                HStack(spacing: 8) {
                    ForEach(files) { file in
                        let isSelected = file.path == selectedFile?.path
                        Button {
                            selectedPath = file.path
                            editing = false
                            draft = file.content
                        } label: {
                            Text(label(for: file.path))
                                .font(.subheadline.weight(isSelected ? .semibold : .regular))
                                .foregroundStyle(isSelected ? Color.white : Color.primary)
                                .padding(.horizontal, 12).padding(.vertical, 6)
                                .background(Capsule().fill(isSelected ? Color.accentColor : Color(uiColor: .secondarySystemGroupedBackground)))
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("agent-memory-tab-\(file.path)")
                    }
                }
                .padding(.vertical, 2)
            }
            .scrollIndicators(.hidden)
        }
    }

    var body: some View {
        NavigationStack {
            Group {
                if let problem {
                    VStack(spacing: 12) {
                        Text(problem).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                        Button("Try Again") { Task { await reload() } }.buttonStyle(.bordered)
                    }
                    .padding(24)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if loading && memory == nil {
                    ProgressView("Loading memory…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let file = selectedFile {
                    if editing {
                        VStack(spacing: 0) {
                            fileBar
                                .padding(.horizontal, 16).padding(.vertical, 8)
                            Divider()
                            TextEditor(text: $draft)
                                .font(.system(.body, design: .monospaced))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                        }
                    } else {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 12) {
                                fileBar
                                HStack(spacing: 6) {
                                    Text(file.path).font(.caption.monospaced()).foregroundStyle(.secondary)
                                    if let updated = file.updatedAt {
                                        Text("\u{00B7} Updated \(MobileDeskView.ago(updated))")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                }
                                let trimmed = file.content.trimmingCharacters(in: .whitespacesAndNewlines)
                                if trimmed.isEmpty {
                                    Text("Empty file").font(.body).foregroundStyle(.secondary)
                                } else {
                                    MarkdownText(text: file.content)
                                        .textSelection(.enabled)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(16)
                        }
                        .refreshable { await reload() }
                    }
                } else {
                    ContentUnavailableView("No Memory Files", systemImage: "brain", description: Text("This Agent hasn't saved any memory files yet."))
                }
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("Memory")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if editing {
                        Button("Cancel") {
                            if let file = selectedFile { draft = file.content }
                            editing = false
                        }
                    } else {
                        Button("Done") { dismiss() }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if let file = selectedFile {
                        if editing {
                            Button(saving ? "Saving…" : "Save") { save(file.path) }
                                .disabled(saving)
                        } else {
                            Button("Edit") {
                                draft = file.content
                                editing = true
                            }
                        }
                    }
                }
            }
            .task { await reload() }
        }
    }

    private func reload() async {
        loading = true
        defer { loading = false }
        do {
            let loaded = try await store.deskAgentMemory(agent.id)
            memory = loaded
            problem = nil
            if selectedPath == nil || !loaded.files.contains(where: { $0.path == selectedPath }) {
                selectedPath = loaded.files.first?.path
            }
            if !editing, let current = selectedFile { draft = current.content }
        } catch {
            problem = error.localizedDescription
        }
    }

    private func save(_ path: String) {
        saving = true
        Task { @MainActor in
            defer { saving = false }
            do {
                let updated = try await store.writeDeskAgentMemory(agent.id, path: path, content: draft)
                memory = updated
                problem = nil
                editing = false
            } catch {
                problem = error.localizedDescription
            }
        }
    }
}

extension MobileStore {
    /// A Desk card's session, as the session lists have it, for its card inside the Desk card.
    func deskSession(_ id: UUID) -> Companion.ChatSummary? {
        chatList?.groups.lazy.flatMap(\.chats).first { $0.id == id }
    }
}
