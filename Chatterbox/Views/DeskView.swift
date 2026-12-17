import AppKit
import Observation
import SwiftUI
import UniformTypeIdentifiers

// The Desk on the Mac, a board: To do · Working · Needs you · Review · Done.
// plans/front-desk.md, plans/desk-board.md
//
// Home's first page: Desk at the top of its left column, the toolbar's Desk button, and
// Go > Desk (⌘0). Needs you and Working come from the sessions this Mac already has (the same
// pending approvals, plans and questions their cards show), so Approve here is the chat's own
// Approve. Requests waiting to be placed (To do), the places they can go, replies that ask you
// something, what was silenced, sessions ready to mark complete and those done come from the
// background service: socket operation "desk" (action get, add, start, ignore, silence,
// complete, reopen, places, threads or options, with the HTTP API's bodies and replies), which
// sends "desk.changed" when they change. Start opens a step
// (DeskStartPopover): the place, a session already there doing the same work to continue, or
// the agent and model for a new one (in a project, a work thread of its session). What starts
// runs in the background, with a note to open it.
//
// Tasks (plans/work-threads.md): a request stays a task once started, linked to its thread.
// Working, Ready and Done show only threads carrying a task (the service's `linked`); Needs you
// shows every thread, marking those that aren't tasks, with Make this a task. To do cards can
// Link a thread; task cards Unlink.

/// A session waiting on you, with what it asks.
// MARK: - The page

/// The Desk as a board: To do · Working · Needs you · Review · Done, side by
/// side at a fixed width, each scrolling on its own; the board scrolls sideways when they don't
/// all fit (shown at Needs you when something does).
struct DeskView: View {
    @Environment(AppModel.self) private var model
    var desk: DeskModel = .shared
    @State private var ask = ""
    @State private var askGoal = ""
    @State private var showingAskGoal = false
    @State private var askPlace: Companion.DeskPlace?
    @State private var pickingAskPlace = false
    @State private var tagFilter: Companion.DeskTagFilter = .all
    @State private var showingAgents = false
    @State private var creatingAgentForPlace: Companion.DeskPlace?
    @State private var editingAgent: Companion.DeskAgent?
    @State private var managingAutomationsFor: Companion.DeskAgent?
    @AppStorage(DeskColumnFolds.key) private var columnFolds = ""
    /// The board has been scrolled to Needs you once.
    @State private var showedNeedsYou = false

    /// A column's width.
    static let columnWidth: CGFloat = 320
    static let collapsedColumnWidth: CGFloat = 46

    /// Known Hubs & projects from the service (falling back to the Mac's own list before places load).
    private var knownPlaces: [Companion.DeskPlace] {
        if !desk.places.isEmpty { return desk.places }
        let hubs = model.activeHubs.map { Companion.DeskPlace(kind: "hub", id: $0.id, name: $0.name, detail: $0.summary) }
        let projects = model.activeSessions
            .filter { $0.record.agentID == nil && $0.record.projectFolder != nil && $0.record.worktreeOf == nil && $0.record.sidechatOf == nil && $0.record.workOf == nil && $0.record.sidequestOf == nil && $0.record.automationID == nil }
            .map { Companion.DeskPlace(kind: "project", id: $0.id, name: $0.projectName, detail: $0.record.brief) }
        return hubs + projects
    }

    /// Tag applied when submitting from the ask box: explicit pick, else the active filter's Hub/project.
    private var effectiveAskPlace: Companion.DeskPlace? {
        if let askPlace { return askPlace }
        if case .place(let name) = tagFilter {
            return knownPlaces.first { $0.kind != "loose" && $0.name.caseInsensitiveCompare(name) == .orderedSame }
                ?? model.activeHubs.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }.map { Companion.DeskPlace(kind: "hub", id: $0.id, name: $0.name, detail: $0.summary) }
                ?? Companion.DeskPlace(kind: "hub", id: nil, name: name, detail: nil)
        }
        return nil
    }

    var body: some View {
        let allSections = desk.sections(in: model)
        let tagsInfo = allSections.tagSummaries(knownPlaces: knownPlaces, placeForRequest: desk.place(for:))
        let sections = allSections.filtered(by: tagFilter, placeForRequest: desk.place(for:))
        // Shared out among the scopes on the Desk, so no two of them match.
        let scopeColors = DeskScopeColor.assign(tagsInfo.tags.map(\.name))
        VStack(spacing: 0) {
            header(sections, tagsInfo: tagsInfo).padding(.horizontal, 28).padding(.top, 24).padding(.bottom, 16)
            Divider()
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    HStack(alignment: .top, spacing: 14) {
                        ForEach(DeskSections.Section.allCases.filter { $0 != .waiting || desk.canHold }) { section in
                            column(section, sections).id(section)
                        }
                    }
                    .padding(20)
                    .frame(maxHeight: .infinity, alignment: .top)
                }
                .onChange(of: sections.needsYou.isEmpty, initial: true) { _, empty in
                    guard !empty, !showedNeedsYou else { return }
                    showedNeedsYou = true
                    let target: DeskSections.Section = !sections.readyNeedsYou.isEmpty ? .ready : .working
                    proxy.scrollTo(target, anchor: .center)
                }
            }
        }
        .environment(\.deskScopeColors, scopeColors)
        .onAppear { desk.appeared() }
        .onDisappear { desk.disappeared() }
        .sheet(item: Binding(get: { desk.editingGoal }, set: { desk.editingGoal = $0 })) { draft in
            DeskGoalEditorSheet(title: draft.title, initial: draft.goal) { updated in
                Task { await desk.setGoal(updated, for: draft.id) }
            }
        }
        .sheet(isPresented: $showingAgents) {
            DeskAgentsSheet(
                desk: desk,
                places: knownPlaces,
                onOpenChat: { sessionID in
                    showingAgents = false
                    Task { await desk.openWhenListed(sessionID, in: model) }
                },
                onOpenAutomations: { agent in
                    showingAgents = false
                    managingAutomationsFor = agent
                }
            )
            .environment(model)
        }
        .sheet(item: $creatingAgentForPlace) { place in
            DeskAgentEditorSheet(existing: nil, initialPlace: place, places: knownPlaces, desk: desk)
                .environment(model)
        }
        .sheet(item: $editingAgent) { agent in
            DeskAgentEditorSheet(existing: agent, initialPlace: nil, places: knownPlaces, desk: desk)
                .environment(model)
        }
        .sheet(item: $managingAutomationsFor) { agent in
            AutomationsSheet(projectFolder: nil, projectName: agent.name, agent: agent)
                .environment(model)
        }
        .accessibilityLabel("Desk, \(sections.summary)")
    }

    private func header(_ sections: DeskSections, tagsInfo: (tags: [DeskSections.TagSummary], untaggedOpen: Int, untaggedTotal: Int, totalOpen: Int)) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text("Desk").font(.largeTitle.weight(.bold)).lineLimit(1)
                if desk.usesStudioDesk {
                    HStack(spacing: 4) {
                        ComputerIcon(Flavor.otherComputer)
                        Text(ComputerNames.shared.displayName(for: Flavor.otherComputer, fallback: Flavor.otherComputer))
                            .font(.caption.weight(.medium)).foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(Capsule().fill(Color.primary.opacity(0.06)))
                }
                Text(sections.summary).font(.title3).foregroundStyle(Color.metadata).lineLimit(1)
                    .deskFrame("summary")
                Spacer()
                let agentCount = desk.agents.count
                let anyAgentRunning = desk.agents.contains { $0.isRunning == true || desk.runningAgents.contains($0.id) }
                Button { model.showView(.agents) } label: {
                    HStack(spacing: 6) {
                        if anyAgentRunning {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: MacViewIcons.shared.icon(for: .agents))
                        }
                        Text(agentCount > 0 ? "Agents (\(agentCount))" : "Agents")
                    }
                }
                .help("Open Agents view (⌘4)")
                .deskFrame("agentsButton")
                Button { Task { await desk.checkSources() } } label: {
                    HStack(spacing: 6) {
                        if desk.checkingSources || desk.snapshot?.sourcePull?.isRunning == true { ProgressView().controlSize(.small) }
                        else { Image(systemName: "arrow.clockwise") }
                        Text(desk.snapshot?.sourcePull?.isRunning == true ? "Checking…" : desk.snapshot?.watch != nil ? "Check now" : "Check for updates")
                    }
                }
                .disabled(desk.checkingSources || desk.snapshot?.sourcePull?.isRunning == true)
                .deskFrame("checkSources")
            }
            askField.frame(maxWidth: 760, alignment: .leading)
            if desk.studioOffline {
                HStack(spacing: 8) {
                    Image(systemName: "wifi.slash").foregroundStyle(.orange)
                    Text("\(ComputerNames.shared.displayName(for: Flavor.otherComputer, fallback: Flavor.otherComputer)) is offline — showing last known Desk.")
                        .font(.callout).foregroundStyle(.secondary)
                    Button("Retry") { desk.refresh() }
                        .controlSize(.small)
                }
                .padding(.horizontal, 12).padding(.vertical, 7)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.10)))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.orange.opacity(0.25), lineWidth: 1))
            }
            if !tagsInfo.tags.isEmpty || tagsInfo.untaggedTotal > 0 || tagFilter != .all {
                filterBar(tagsInfo)
            }
            if case .place(let activeName) = tagFilter {
                filteredAgentStrip(for: activeName)
            }
            if let watch = desk.snapshot?.watch {
                // The always-on Desk: what it watches, when it last looked, any problem.
                let problem = watch.sources.first { $0.problem != nil }
                let checked = watch.sources.compactMap(\.lastChecked).max()
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Circle().fill(problem == nil ? Color.green : Color.orange).frame(width: 7, height: 7)
                        Text("Watching " + watch.sources.map(\.name).joined(separator: " · ")
                             + (checked.map { " · checked " + $0.formatted(.relative(presentation: .named)) } ?? ""))
                    }
                    if let problem { Text("\(problem.name): \(problem.problem ?? "")").foregroundStyle(.orange) }
                    Text(DeskWatchText.detail(watch)).foregroundStyle(Color.metadata)
                }
                .font(.callout).lineLimit(2).deskFrame("deskWatch")
            } else if let pull = desk.snapshot?.sourcePull {
                Group {
                    if !pull.isRunning, let problem = pull.problem {
                        Text(problem)
                    } else if !pull.isRunning, let result = pull.result, result.complete {
                        Text("Checked \(result.finishedAt.formatted(.relative(presentation: .numeric))) · \(result.summary)")
                    } else if let date = pull.lastRequestedAt {
                        Text("Last requested \(date.formatted(.relative(presentation: .numeric)))")
                    }
                }.font(.callout).foregroundStyle(Color.metadata).lineLimit(3).deskFrame("sourcePullStatus")
            }
            if let started = desk.startedNote {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    Text("\(started.continued ? "Continued" : "Started") in \(started.name)").lineLimit(1)
                    Button("Open") { Task { await desk.openWhenListed(started.chat, in: model) }; desk.startedNote = nil }
                        .buttonStyle(.link)
                    Button { desk.startedNote = nil } label: { Image(systemName: "xmark") }
                        .buttonStyle(.borderless).help("Dismiss").accessibilityLabel("Dismiss")
                }
                .font(.callout)
                .deskFrame("startedNote")
                .task(id: started.chat) { try? await Task.sleep(for: .seconds(8)); if desk.startedNote?.chat == started.chat { desk.startedNote = nil } }
            }
            // Silenced: a few seconds to take it back.
            if let silenced = desk.silencedNote {
                HStack(spacing: 8) {
                    Image(systemName: "bell.slash.fill").foregroundStyle(.indigo)
                    Text("Silenced \(DeskText.context(title: silenced.waiting.title, place: silenced.waiting.place, subtitle: silenced.waiting.subtitle))").lineLimit(1)
                    Button("Undo") { Task { await desk.unsilence(silenced.waiting) } }
                        .buttonStyle(.link)
                        .deskFrame("undoSilence")
                    Button { desk.silencedNote = nil } label: { Image(systemName: "xmark") }
                        .buttonStyle(.borderless).help("Dismiss").accessibilityLabel("Dismiss")
                }
                .font(.callout)
                .deskFrame("silencedNote")
                .task(id: silenced.silenceKey) {
                    try? await Task.sleep(for: .seconds(8))
                    if desk.silencedNote?.silenceKey == silenced.silenceKey { desk.silencedNote = nil }
                }
            }
            if let problem = desk.problem {
                HStack(spacing: 6) {
                    Image(systemName: desk.unsupported ? "info.circle" : "exclamationmark.triangle")
                    Text(problem).lineLimit(2)
                    Button { desk.problem = nil } label: { Image(systemName: "xmark") }
                        .buttonStyle(.borderless).help("Dismiss").accessibilityLabel("Dismiss")
                }
                .font(.caption).foregroundStyle(desk.unsupported ? Color.secondary : Color.orange)
            }
        }
    }

    private var askField: some View {
        let selectedPlace = effectiveAskPlace
        let hasGoal = !askGoal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "plus.bubble").foregroundStyle(Color.metadata)
                TextField("What needs doing?", text: $ask).textFieldStyle(.plain)
                    .onSubmit(submit)
                    .disabled(desk.adding)
                    .accessibilityLabel("What needs doing?")
                Button {
                    withAnimation(.easeOut(duration: 0.15)) { showingAskGoal.toggle() }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "target")
                            .font(.caption)
                        Text(hasGoal ? "Goal set" : "Goal")
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                    }
                    .foregroundStyle((showingAskGoal || hasGoal) ? Color.accentColor : Color.secondary)
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(
                        Capsule().fill((showingAskGoal || hasGoal) ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.06))
                    )
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(desk.adding)
                .help("Define our combined goal for this task (what done looks like together — waits in To do instead of auto-starting).")
                .deskFrame("askGoalToggle")
                Button { pickingAskPlace = true } label: {
                    HStack(spacing: 4) {
                        Image(systemName: selectedPlace.map(DeskText.icon(place:)) ?? "tag")
                            .font(.caption)
                        Text(selectedPlace?.name ?? "Tag")
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(Color.metadata)
                    }
                    .foregroundStyle(selectedPlace != nil ? Color.accentColor : Color.secondary)
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(
                        Capsule().fill(selectedPlace != nil ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.06))
                    )
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(desk.adding)
                .help(selectedPlace.map { "Tagged to \($0.name). Click to change Hub or project." } ?? "Tag to a Hub or project (or let the Desk suggest one)")
                .popover(isPresented: $pickingAskPlace, arrowEdge: .bottom) {
                    DeskAskPlacePicker(current: selectedPlace, desk: desk, fallbackPlaces: knownPlaces) { picked in
                        askPlace = picked
                        pickingAskPlace = false
                    }
                }
                .deskFrame("askPlace")
                if desk.adding {
                    ProgressView().controlSize(.small)
                } else if !ask.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Button("Add to Desk", action: submit).controlSize(.small)
                }
            }
            if showingAskGoal || hasGoal {
                Divider().opacity(0.5)
                HStack(spacing: 8) {
                    Image(systemName: "target").foregroundStyle(Color.accentColor)
                    TextField("Our goal (optional — what does done look like together?)", text: $askGoal)
                        .textFieldStyle(.plain)
                        .font(.callout)
                        .onSubmit(submit)
                        .disabled(desk.adding)
                        .accessibilityLabel("Combined goal")
                        .deskFrame("askGoal")
                    if hasGoal || showingAskGoal {
                        Button {
                            askGoal = ""
                            withAnimation(.easeOut(duration: 0.15)) { showingAskGoal = false }
                        } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(Color.metadata)
                        }
                        .buttonStyle(.plain)
                        .help("Clear goal")
                    }
                }
            }
        }
        .padding(9).background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 8))
        .help("Type what needs doing, optionally define our combined goal, and tag it to a Hub or project.")
        .deskFrame("ask")
    }

    private func filterBar(_ info: (tags: [DeskSections.TagSummary], untaggedOpen: Int, untaggedTotal: Int, totalOpen: Int)) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                filterChip(title: "All", icon: nil, count: info.totalOpen, filter: .all, key: "all")
                let colors = DeskScopeColor.assign(info.tags.map(\.name))
                ForEach(info.tags) { tag in
                    let icon = tag.kind == "studio" ? "paintpalette" : tag.kind == "project" ? "folder" : "tag"
                    filterChip(title: tag.name, icon: icon, count: tag.openCount, filter: .place(tag.name), key: tag.name.lowercased(),
                               tint: DeskScopeColor.color(tag.name, in: colors))
                }
                if case .places(let label, let names) = tagFilter {
                    let count = info.tags.filter { t in names.contains { t.name.caseInsensitiveCompare($0) == .orderedSame } }.reduce(0) { $0 + $1.openCount }
                    filterChip(title: label, icon: "square.stack", count: count, filter: tagFilter, key: "agent:" + label.lowercased())
                }
                if case .place(let activeName) = tagFilter,
                   !info.tags.contains(where: { $0.name.caseInsensitiveCompare(activeName) == .orderedSame }) {
                    filterChip(title: activeName, icon: "tag", count: 0, filter: .place(activeName), key: activeName.lowercased())
                }
                if info.untaggedTotal > 0 || tagFilter == .untagged {
                    filterChip(title: "Untagged", icon: "tag.slash", count: info.untaggedOpen, filter: .untagged, key: "untagged")
                }
            }
            .padding(.vertical, 1)
        }
        .deskFrame("tagFilterBar")
    }

    /// `tint`: a scope's own color (DeskScopeColor), the same as its tag on the cards.
    private func filterChip(title: String, icon: String?, count: Int, filter: Companion.DeskTagFilter, key: String, tint: Color? = nil) -> some View {
        let selected = tagFilter == filter
        return Button {
            withAnimation(.easeOut(duration: 0.16)) {
                tagFilter = (selected && filter != .all) ? .all : filter
                askPlace = nil
            }
        } label: {
            HStack(spacing: 5) {
                if let icon {
                    Image(systemName: icon)
                        .font(.caption2.weight(.medium))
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
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(Capsule().fill(selected ? (tint ?? Color.accentColor) : (tint?.opacity(0.14) ?? Color.primary.opacity(0.065))))
            .overlay(Capsule().strokeBorder(selected ? Color.clear : (tint?.opacity(0.3) ?? Color.primary.opacity(0.08)), lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityLabel(count > 0 ? "\(title), \(count)" : title)
        .deskFrame("filter:" + key)
    }

    @ViewBuilder
    private func filteredAgentStrip(for placeName: String) -> some View {
        let matchedPlace = knownPlaces.first { $0.kind != "loose" && $0.name.caseInsensitiveCompare(placeName) == .orderedSame }
        let matched = desk.agents.first { agent in
            agent.matchesPlaceName(placeName, placeID: matchedPlace?.id)
        }
        if let agent = matched {
            let running = agent.isRunning == true || desk.runningAgents.contains(agent.id)
            HStack(spacing: 10) {
                DeskAgentAvatar(agent: agent, size: 28)
                Text(agent.name)
                    .font(.callout.weight(.semibold))
                if let checked = agent.lastCheckedAt {
                    Text("Checked \(DeskText.ago(checked))" + (agent.lastSummary.map { " (\($0))" } ?? ""))
                        .font(.caption).foregroundStyle(Color.metadata)
                } else {
                    Text("Ready · \(agent.automationCount ?? 0) automation\((agent.automationCount ?? 0) == 1 ? "" : "s")")
                        .font(.caption).foregroundStyle(Color.metadata)
                }
                Spacer(minLength: 8)
                Button {
                    Task { await desk.runAgent(agent.id) }
                } label: {
                    HStack(spacing: 4) {
                        if running { ProgressView().controlSize(.mini) }
                        else { Image(systemName: "arrow.clockwise") }
                        Text(running ? "Checking…" : "Check now")
                    }
                }
                .controlSize(.small)
                .disabled(running)
                Button("Automations") { managingAutomationsFor = agent }
                    .controlSize(.small)
                Button("Chat") { Task { await desk.openWhenListed(agent.sessionID, in: model) } }
                    .controlSize(.small)
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.045)))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.08), lineWidth: 1))
            .deskFrame("filteredAgentStrip")
        } else {
            HStack(spacing: 8) {
                Button {
                    creatingAgentForPlace = matchedPlace
                        ?? model.activeHubs.first { $0.name.caseInsensitiveCompare(placeName) == .orderedSame }.map { Companion.DeskPlace(kind: "hub", id: $0.id, name: $0.name, detail: $0.summary) }
                        ?? Companion.DeskPlace(kind: "hub", id: nil, name: placeName, detail: nil)
                } label: {
                    Label("Add an Agent for \(placeName)…", systemImage: "person.badge.plus")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .foregroundStyle(Color.metadata)
                Spacer()
            }
        }
    }

    private func submit() {
        let text = ask
        let goal = askGoal
        let place = effectiveAskPlace
        Task {
            if await desk.add(text, place: place, goal: goal), ask == text {
                ask = ""
                askGoal = ""
                showingAskGoal = false
            }
        }
    }

    /// A column, or its narrow strip when collapsed: an empty column closes by itself, and any
    /// column can be closed or opened by hand (DeskColumnFolds).
    @ViewBuilder private func column(_ section: DeskSections.Section, _ sections: DeskSections) -> some View {
        let count = sections.count(section)
        let urgent = (section == .working && !sections.workingNeedsYou.isEmpty)
            || (section == .ready && !sections.readyNeedsYou.isEmpty)
        if DeskColumnFolds.isCollapsed(section.key, count: count, in: columnFolds) {
            collapsedColumn(section, count: count, urgent: urgent)
        } else {
            openColumn(section, sections)
        }
    }

    /// Working's count is marked while something in it waits on you.
    private func countPill(_ section: DeskSections.Section, count: Int, urgent: Bool = false) -> some View {
        return Text("\(count)").font(.caption.weight(.semibold).monospacedDigit())
            .foregroundStyle(urgent ? Color(nsColor: .windowBackgroundColor) : Color.metadata)
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(Capsule().fill(urgent ? Color.attention : Color.primary.opacity(0.08)))
            .deskFrame("count:" + section.key)
    }

    /// A collapsed column: its count, and its name down the side. A click opens it.
    private func collapsedColumn(_ section: DeskSections.Section, count: Int, urgent: Bool = false) -> some View {
        Button {
            withAnimation(.easeOut(duration: 0.18)) { columnFolds = DeskColumnFolds.toggled(section.key, count: count, in: columnFolds) }
        } label: {
            VStack(spacing: 10) {
                countPill(section, count: count, urgent: urgent)
                Text(section.rawValue).font(.subheadline.weight(.semibold)).foregroundStyle(count == 0 ? Color.metadata : Color.primary)
                    .lineLimit(1).fixedSize()
                    .rotationEffect(.degrees(90))
                    .frame(width: 20, height: section == .waiting ? 168 : 110)
                Spacer(minLength: 0)
            }
            .padding(.top, 12)
            .frame(width: Self.collapsedColumnWidth)
            .frame(maxHeight: .infinity, alignment: .top)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.primary.opacity(0.035)))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.07)))
        .help(count == 0 ? "\(section.rawValue): \(section.empty) Click to open the column." : "Open \(section.rawValue) (\(count))")
        .accessibilityLabel("\(section.rawValue), \(count), collapsed")
        .accessibilityHint("Opens the column")
        .deskFrame("collapsed:" + section.key)
        .deskFrame("section:" + section.key)
    }

    /// One column: its name and count, then its cards (or one quiet line), scrolling on its own.
    private func openColumn(_ section: DeskSections.Section, _ sections: DeskSections) -> some View {
        let count = sections.count(section)
        let urgent = (section == .working && !sections.workingNeedsYou.isEmpty)
            || (section == .ready && !sections.readyNeedsYou.isEmpty)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(section.rawValue).font(.headline).lineLimit(1)
                    .help(section.help ?? section.rawValue)
                countPill(section, count: count, urgent: urgent)
                Spacer(minLength: 0)
                if section == .done, count > 0, desk.canSilence {
                    Button("Clear") { Task { await desk.clearDone(sections.done) } }
                        .buttonStyle(.borderless)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Color.metadata)
                        .help(tagFilter == .all ? "Dismiss all cards from Done — keeps archived sessions" : "Dismiss visible \(tagFilter.title) cards from Done — keeps archived sessions")
                        .accessibilityLabel("Clear Done")
                        .deskFrame("clearDone")
                }
                Button {
                    withAnimation(.easeOut(duration: 0.18)) { columnFolds = DeskColumnFolds.toggled(section.key, count: count, in: columnFolds) }
                } label: { Image(systemName: "chevron.left.to.line").font(.caption.weight(.semibold)) }
                    .buttonStyle(.borderless).foregroundStyle(Color.metadata)
                    .help("Collapse this column")
                    .accessibilityLabel("Collapse \(section.rawValue)")
                    .deskFrame("collapse:" + section.key)
            }
            .padding(.horizontal, 14).padding(.top, 12).padding(.bottom, 10)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if count == 0 {
                        Text(tagFilter == .all ? section.empty : "No \(tagFilter.title) tasks here.").font(.callout).foregroundStyle(Color.metadata)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 4).padding(.vertical, 6)
                            .deskFrame("empty:" + section.key)
                    }
                    cards(section, sections)
                }
                .padding(.horizontal, 10).padding(.bottom, 12)
                .animation(.easeOut(duration: 0.2), value: ids(section, sections))
            }
            .scrollIndicators(.automatic)
        }
        .frame(width: Self.columnWidth)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.primary.opacity(0.035)))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.07)))
        .deskFrame("section:" + section.key)
    }

    @ViewBuilder private func cards(_ section: DeskSections.Section, _ sections: DeskSections) -> some View {
        switch section {
        case .todo:
            ForEach(sections.incoming) { DeskRequestRow(request: $0, desk: desk) }
        case .working:
            ForEach(sections.workingNeedsYou) { DeskNeedRow(need: $0, desk: desk) }
            ForEach(sections.working) { DeskWorkingCard(item: $0, desk: desk) }
        case .ready:
            ForEach(sections.readyNeedsYou) { DeskNeedRow(need: $0, desk: desk) }
            ForEach(sections.ready) { DeskReadyRow(item: $0, desk: desk) }
            if !sections.silenced.isEmpty { DeskSilencedRows(items: sections.silenced, desk: desk) }
        case .waiting:
            ForEach(sections.onHold) { DeskHeldRow(item: $0, desk: desk) }
        case .done:
            ForEach(sections.done) { DeskDoneRow(item: $0, desk: desk) }
        }
    }

    private func ids(_ section: DeskSections.Section, _ sections: DeskSections) -> [UUID] {
        switch section {
        case .todo: sections.incoming.map(\.id)
        case .working: sections.workingNeedsYou.map(\.id) + sections.working.map(\.id)
        case .ready: sections.readyNeedsYou.map(\.id) + sections.ready.map(\.id)
        case .waiting: sections.onHold.map(\.id)
        case .done: sections.done.map(\.id)
        }
    }
}

/// A card on the board: a raised fill with a hairline, or the colour it's marked with.
extension View {
    func deskCard(fill: Color = Color(nsColor: .controlBackgroundColor), stroke: Color = Color.primary.opacity(0.1), width: CGFloat = 1) -> some View {
        padding(12)
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .background(RoundedRectangle(cornerRadius: 10).fill(fill))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(stroke, lineWidth: width))
    }
}
