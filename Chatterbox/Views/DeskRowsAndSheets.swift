import AppKit
import Observation
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Needs you

/// A session waiting on you. An approval or plan is the one approval card (ApprovalPanel):
/// Allow, Allow for Session or Deny right here. Questions and a reply that asks: Open. The bell
/// silences it (with Undo); the square opens its session.
struct DeskNeedRow: View {
    @Environment(AppModel.self) private var model
    let need: DeskNeed
    let desk: DeskModel
    @State private var hovered = false

    private var waiting: Companion.DeskWaiting { need.waiting }
    /// Where it is shows as the tag above, so the title line names only the session (its own
    /// subtitle when the session is the project itself, named as the tag is).
    private var context: String {
        if let place = waiting.place, place == waiting.title, let subtitle = waiting.subtitle { return subtitle }
        return DeskText.context(title: waiting.title, place: nil, subtitle: waiting.subtitle)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let place = waiting.place { DeskScopeTag(name: place) }
            if need.canDecide {
                ApprovalPanel(context: context, ask: waiting.text, command: need.detail, isPlan: waiting.kind == "plan",
                              isScope: waiting.kind == "scope", allowForSessionOption: waiting.kind != "scope",
                              frame: { name, rect in
                                  #if DEBUG
                                  DeskDebug.frames["\(name):\(need.id)"] = rect
                                  #endif
                              }) { desk.decide(need, $0, in: model) }
            } else {
                Label(DeskText.label(kind: waiting.kind), systemImage: DeskText.icon(kind: waiting.kind))
                    .font(.caption.weight(.semibold)).foregroundStyle(Color.attention)
                Text(context).font(.headline).lineLimit(2)
                Text(waiting.text).font(.callout).lineLimit(4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let draftTitle = waiting.draftTitle, !draftTitle.isEmpty {
                    DeskDraftReadyPill(title: draftTitle)
                }
                HStack(spacing: 8) {
                    Button("Open") { desk.open(waiting.chatID, in: model) }
                        .help(waiting.kind == "questions" ? "Answer in the session" : "Reply in the session")
                        .deskFrame("open:\(need.id)")
                }
                .padding(.top, 4)
            }
            DeskTaskLine(chatID: waiting.chatID, task: waiting.task, text: waiting.taskText, desk: desk)
            if let goal = waiting.goal, !goal.isEmpty {
                DeskGoalLine(goal: goal, edit: waiting.task.map { id in { desk.editingGoal = .init(id: id, title: waiting.taskText ?? waiting.title, goal: goal) } })
                    .deskFrame("goal:\(need.id)")
            }
            if waiting.autoStarted == true { DeskAutoStartedTag().deskFrame("auto:\(need.id)") }
            DeskSourceLine(id: waiting.task ?? waiting.chatID, origin: waiting.origin, check: waiting.check, matchLabel: "Mark complete",
                           match: { Task { await desk.completeChat(waiting.chatID) } },
                           writeBack: waiting.task.map { task in { Task { await desk.writeBack(task, in: model) } } })
        }
        .deskCard(fill: Color.attention.opacity(hovered ? 0.08 : 0.045), stroke: Color.attention.opacity(0.8), width: 1.5)
        .overlay(alignment: .topTrailing) {
            HStack(spacing: 10) {
                if desk.canSilence { silenceButton }
                if need.canDecide {
                    Button { desk.open(waiting.chatID, in: model) } label: { Image(systemName: "arrow.up.forward.square") }
                        .buttonStyle(.borderless).foregroundStyle(Color.metadata)
                        .help("Open the session").accessibilityLabel("Open \(waiting.title)")
                        .deskFrame("open:\(need.id)")
                }
            }
            .padding(12)
        }
        .onHover { hovered = $0 }
        .contextMenu {
            Button("Open Session") { desk.open(waiting.chatID, in: model) }
            Button("Sync Updates", systemImage: "arrow.triangle.2.circlepath") { Task { await desk.syncTask(waiting.task ?? waiting.chatID, in: model) } }
            DeskTaskMenuItems(chatID: waiting.chatID, task: waiting.task, taskTitle: waiting.taskText ?? waiting.title, goal: waiting.goal, desk: desk)
            if desk.canSilence {
                Divider()
                Button("Silence", systemImage: "bell.slash") { Task { await desk.silence(need) } }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(context), \(DeskText.label(kind: waiting.kind)): \(waiting.text)")
        .accessibilityAction(named: "Silence") { Task { await desk.silence(need) } }
        .deskFrame("needs:\(need.id)")
    }

    /// Off the Desk without answering it; it shows again when something new waits.
    private var silenceButton: some View {
        Button { Task { await desk.silence(need) } } label: { Image(systemName: "bell.slash") }
            .buttonStyle(.borderless)
            .foregroundStyle(Color.metadata)
            .help(need.canDecide
                  ? "Silence: take this off the Desk on every device without answering it. It stays waiting in the session."
                  : "Silence: take this off the Desk on every device. A new question from this session shows again.")
            .accessibilityLabel("Silence")
            .deskFrame("silence:\(need.id)")
    }
}

/// The foot of Needs you: what was silenced (on any device), folded into one quiet row ("2
/// silenced"); opened, each with Unsilence, which puts it back on the Desk everywhere.
struct DeskSilencedRows: View {
    let items: [Companion.DeskWaiting]
    let desk: DeskModel
    @State private var open = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button { withAnimation(.easeOut(duration: 0.15)) { open.toggle() } } label: {
                HStack(spacing: 6) {
                    Image(systemName: "bell.slash")
                    Text("\(items.count) silenced")
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.right").font(.caption.weight(.semibold)).rotationEffect(.degrees(open ? 90 : 0))
                }
                .font(.callout.weight(.medium)).foregroundStyle(Color.metadata)
                .padding(.horizontal, 12).padding(.vertical, 9)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Taken off the Desk, still waiting in their sessions")
            .accessibilityValue(open ? "Shown" : "Hidden")
            .deskFrame("silencedRow")
            if open {
                ForEach(items) { item in
                    Divider().padding(.leading, 12)
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(DeskText.context(title: item.title, place: item.place, subtitle: item.subtitle)).font(.callout.weight(.medium)).lineLimit(1)
                            Text("\(DeskText.label(kind: item.kind)): \(item.text)").font(.caption).foregroundStyle(Color.metadata).lineLimit(2)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        Button("Unsilence") { Task { await desk.unsilence(item) } }
                            .controlSize(.small)
                            .help("Put it back on the Desk, on every device")
                            .deskFrame("unsilence:\(item.id)")
                    }
                    .padding(.horizontal, 12).padding(.vertical, 7)
                }
            }
        }
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.03)))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.08)))
        .padding(.top, 4)
    }
}

/// A session's Studio or project, quietly.
// MARK: - To do

struct DeskRequestRow: View {
    @Environment(AppModel.self) private var model
    let request: Companion.DeskRequest
    let desk: DeskModel
    @State private var choosing = false
    @State private var starting = false
    @State private var linking = false
    @State private var expanded = false

    private var ageText: String {
        let age = ShortAge.string(since: request.createdAt)
        let prefix = request.agentName != nil || request.suggested == true ? "Agent" : nil
        return [prefix, age.isEmpty ? "now" : age].compactMap { $0 }.joined(separator: " \u{00B7} ")
    }

    var body: some View {
        let place = desk.place(for: request)
        let busy = desk.busy.contains(request.id)
        let note = request.note?.trimmingCharacters(in: .whitespacesAndNewlines)
        let goal = request.goal?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasNote = note.map { !$0.isEmpty } ?? false
        let hasGoal = goal.map { !$0.isEmpty } ?? false
        VStack(alignment: .leading, spacing: 8) {
            // Top row: scope/place picker on the left, quiet age on the right.
            HStack(spacing: 8) {
                Button { choosing = true } label: { DeskPlaceChip(place: place) }
                    .buttonStyle(.plain)
                    .help(place == nil ? "Nothing clearly fits: choose where this goes" : "Where it starts. Click to choose another place.")
                    .popover(isPresented: $choosing, arrowEdge: .bottom) {
                        DeskPlacePicker(request: request, desk: desk) { choosing = false }
                    }
                    .deskFrame("chip:\(request.id)")
                Spacer(minLength: 4)
                Text(ageText)
                    .font(.caption)
                    .foregroundStyle(Color.metadata)
                    .lineLimit(1)
                    .help(DeskText.origin(request))
            }
            Text(request.text).font(.body.weight(.medium)).lineLimit(4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
            if let confidence = request.confidence { DeskConfidenceLine(confidence: confidence).deskFrame("confidence:\(request.id)") }
            // One compact secondary context block: Note (or Goal if no note), click to expand/edit.
            if hasNote, let note {
                VStack(alignment: .leading, spacing: 5) {
                    Text(note)
                        .font(.subheadline)
                        .foregroundStyle(Color.metadata)
                        .lineLimit(expanded ? nil : 2)
                        .fixedSize(horizontal: false, vertical: true)
                    if expanded, hasGoal, let goal {
                        Button {
                            desk.editingGoal = .init(id: request.id, title: request.text, goal: goal)
                        } label: {
                            Label(goal, systemImage: "target")
                                .font(.caption)
                                .foregroundStyle(Color.accentColor)
                                .multilineTextAlignment(.leading)
                        }
                        .buttonStyle(.plain)
                        .help("Click to edit goal")
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture { withAnimation(.easeOut(duration: 0.15)) { expanded.toggle() } }
                .help(expanded ? "Click to collapse" : (hasGoal ? "Click to expand note and goal" : note))
                .modifier(OptionalDeskFrame(key: hasGoal ? "goal:\(request.id)" : nil))
            } else if hasGoal, let goal {
                Button {
                    desk.editingGoal = .init(id: request.id, title: request.text, goal: goal)
                } label: {
                    Label(goal, systemImage: "target")
                        .font(.subheadline)
                        .foregroundStyle(Color.metadata)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain)
                .help("Goal: \(goal) (click to edit)")
                .deskFrame("goal:\(request.id)")
            }
            if let reason = request.suggestedDoneReason, !reason.isEmpty {
                DeskSuggestDoneBanner(reason: reason) { Task { await desk.markDone(request) } }
            }
            DeskSourceLine(id: request.id, origin: request.origin, check: request.check,
                           writeBack: { Task { await desk.writeBack(request.id, in: model) } })
            HStack(spacing: 6) {
                if busy { ProgressView().controlSize(.small) }
                // The place chip at the top changes the place; with none yet, Start asks for one first.
                Button(busy ? "Starting\u{2026}" : "Start") { if place == nil { choosing = true } else { starting = true } }
                    .buttonStyle(.accent)
                    .fixedSize()
                    .disabled(busy)
                    .help(place.map { "Start in \($0.name): choose the model, or continue a session already there" } ?? "Choose a place, then start")
                    .popover(isPresented: $starting, arrowEdge: .bottom) {
                        DeskStartPopover(step: DeskStartStep(request: request, desk: desk)) { starting = false }
                    }
                    .deskFrame("start:\(request.id)")
                Spacer(minLength: 0)
                Button { Task { await desk.markDone(request) } } label: {
                    Image(systemName: "checkmark")
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .disabled(busy)
                .help("Mark done (finished outside Chatterbox)")
                .accessibilityLabel("Mark done")
                .deskFrame("markDone:\(request.id)")
                Button { Task { await desk.ignore(request) } } label: {
                    Image(systemName: "trash")
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .disabled(busy)
                .help("Remove from Desk")
                .accessibilityLabel("Remove")
                .deskFrame("ignore:\(request.id)")
            }
            .padding(.top, 2)
        }
        .deskCard()
        .popover(isPresented: $linking, arrowEdge: .bottom) {
            if let place {
                DeskLinkPopover(request: request, place: place, desk: desk) { linking = false }
            }
        }
        .accessibilityElement(children: .contain)
        .contextMenu {
            if desk.hasTasks, place != nil {
                Button("Link a Thread…", systemImage: "link") { linking = true }
            }
            Button("Sync Updates", systemImage: "arrow.triangle.2.circlepath") { Task { await desk.syncTask(request.id, in: model) } }
            Button(request.goal == nil ? "Set Goal…" : "Edit Goal…", systemImage: "target") {
                desk.editingGoal = .init(id: request.id, title: request.text, goal: request.goal ?? "")
            }
            if desk.canHold {
                Button("Waiting for response", systemImage: "ellipsis.bubble") { Task { await desk.hold(request.id, waiting: true) } }
                Button("Move to Waiting", systemImage: "clock") { Task { await desk.hold(request.id) } }
            }
        }
        .accessibilityLabel("Request: \(request.text)")
        .deskFrame("request:\(request.id)")
    }
}

struct OptionalDeskFrame: ViewModifier {
    let key: String?
    func body(content: Content) -> some View {
        if let key { content.deskFrame(key) } else { content }
    }
}

/// Where a request will start, or "Choose a place" when nothing clearly fits.
struct DeskPlaceChip: View {
    let place: Companion.DeskPlace?
    @Environment(\.deskScopeColors) private var colors
    var body: some View {
        let tint = place.map { DeskScopeColor.color($0.name, in: colors) }
        HStack(spacing: 5) {
            Image(systemName: place.map(DeskText.icon(place:)) ?? "mappin.and.ellipse")
            Text(place?.name ?? "Choose a place").lineLimit(1)
            Image(systemName: "chevron.down").font(.caption2.weight(.semibold)).foregroundStyle(Color.metadata)
        }
        .font(.callout.weight(.medium))
        .foregroundStyle(tint ?? Color.attention)
        .padding(.horizontal, 10).padding(.vertical, 5)
        .background(Capsule().fill((tint ?? Color.attention).opacity(tint == nil ? 0.12 : 0.18)))
        .overlay(Capsule().strokeBorder((tint ?? Color.attention).opacity(tint == nil ? 0.6 : 0.35)))
        .contentShape(Capsule())
    }
}

/// Start's step, for one request: the model it runs on, and sessions already in its place
/// doing the same work (a clear match is chosen). The model shows the chosen session's own (or
/// a new session's, as New Chat would start one there) until one is picked here; continuing on
/// another switches that session to it. Tests drive it directly.
@MainActor
@Observable
final class DeskStartStep {
    let request: Companion.DeskRequest
    @ObservationIgnored let desk: DeskModel
    /// Sessions in the place like this work; nil while they load.
    private(set) var threads: [Companion.DeskThread]?
    /// The session to continue; nil: a new one. `choose` changes it.
    private(set) var continuing: UUID?
    /// The model shown: the choice's own, or with the picks made here; nil from an older service.
    private(set) var options: Companion.ChatOptions?
    /// The chosen session's own model (or a new session's), to tell a switch.
    private(set) var base: Companion.ChatOptions?
    /// Picked here by hand; then choosing another session keeps them.
    private(set) var picks = Companion.SettingsRequest()
    private(set) var loaded = false

    /// The task's name, editable before it starts.
    var title: String
    /// Filter across every open session in the place (including ones beyond the top 5 matches).
    var threadSearch = ""

    init(request: Companion.DeskRequest, desk: DeskModel) {
        self.request = request
        self.desk = desk
        title = request.text
    }

    var place: Companion.DeskPlace? { desk.place(for: request) }
    var continued: Companion.DeskThread? { threads?.first { $0.id == continuing } }
    /// Starting new: in a project, a work thread of its session (plans/work-threads.md).
    var newTitle: String { place?.kind == "project" ? "New work thread for \(place?.name ?? "the project")" : "New session" }
    var newDetail: String {
        place?.kind == "project" ? "A fresh thread in \(place?.name ?? "the project"); its result goes back to the project's session"
            : "In \(place?.name ?? "this place")"
    }
    /// The provider in use: an open model's, or the agent's.
    var provider: String { options.map { $0.openModel != nil ? "open" : $0.backend } ?? "claude" }

    /// Picked here, and not what the chosen session (or a new one) runs on already.
    var switching: Bool {
        guard !picks.isEmpty, let options, let base else { return false }
        return !options.sameModel(as: base)
    }
    /// Continuing on another agent waits until the session's reply is done.
    var blocked: Bool {
        guard let continued, continued.isRunning, switching else { return false }
        return options?.backend != base?.backend
    }
    /// What Continue does: the session's next message, on its model or switched to the one picked.
    var continueNote: String? {
        guard let continued else { return nil }
        let said = "It goes to that session as its next message"
        guard switching else { return "\(said), on its own model (\(Self.chip(base) ?? continued.settings ?? "as it is"))." }
        if blocked { return "\(said). It's working now, so its agent can change only once it's done." }
        return "\(said), switching it to \(Self.chip(options) ?? "the model picked")."
    }

    /// The model as its chip reads: "Opus 5.5 · Medium" (with none chosen, the model's default).
    static func chip(_ options: Companion.ChatOptions?) -> String? {
        guard let options else { return nil }
        if let open = options.openModel { return "\(open) \u{00B7} PC" }
        guard let model = options.currentModel else { return nil }
        guard !model.efforts.isEmpty else { return model.name }
        let level = options.effort.isEmpty ? model.defaultEffort.map(EffortNames.label) ?? "Default effort" : EffortNames.label(options.effort)
        return "\(model.name) \u{00B7} \(level)"
    }

    /// The place's sessions (best matches first, then every other open session), and the model; picks start over.
    func load() async {
        guard let place else { return }
        picks = .init()
        threadSearch = ""
        let all = await desk.allThreads(for: request, in: place)
        let found = all.isEmpty ? await desk.threads(for: request, in: place) : all
        threads = found
        continuing = found.first { $0.match == "clear" }?.id
        await follow()
        loaded = true
    }

    /// Sessions shown in the Start list: when searching, every matching open session in the place;
    /// otherwise the top 5 suggested matches (plus any non-top-5 session the user picked from search).
    var visibleThreads: [Companion.DeskThread] {
        guard let all = threads, !all.isEmpty else { return [] }
        let query = threadSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        if !query.isEmpty {
            return all.filter { thread in
                thread.title.localizedCaseInsensitiveContains(query)
                    || (thread.detail?.localizedCaseInsensitiveContains(query) == true)
                    || (thread.task?.localizedCaseInsensitiveContains(query) == true)
            }
        }
        var list = Array(all.filter { $0.match != "other" }.prefix(5))
        if let continuing, !list.contains(where: { $0.id == continuing }),
           let picked = all.first(where: { $0.id == continuing }) {
            list.insert(picked, at: 0)
        }
        return list
    }

    /// Continue in a session already there, or (nil) start a new one; the model follows the
    /// choice unless one was picked here.
    func choose(_ chat: UUID?) async {
        guard chat != continuing else { return }
        continuing = chat
        await follow()
    }

    private func follow() async {
        guard let place else { return }
        let target = continuing
        let own = await desk.options(in: place, picks: .init(), chat: target)
        // Chosen again meanwhile: that one's answer counts.
        guard target == continuing else { return }
        base = own
        if picks.isEmpty { options = own }
    }

    /// One change to the agent, model or effort, as New Chat takes it.
    func pick(_ change: Companion.SettingsRequest) async {
        guard let place else { return }
        picks.add(change, backend: options?.backend)
        if let fresh = await desk.options(in: place, picks: picks, chat: continuing) { options = fresh }
    }

    /// A model of `provider`'s ("claude", "codex" or "open"), as picking it would change things.
    func change(picking id: String, of provider: String) -> Companion.SettingsRequest {
        switch provider {
        case "open": .init(openModel: id)
        case options?.backend: .init(model: id)
        default: .init(backend: provider, model: id)
        }
    }

    func models(of provider: String) -> [Companion.ModelOption] {
        switch provider {
        case "open": options?.openModels ?? []
        default: options?.models(for: provider) ?? []
        }
    }

    func start() async {
        // Only what was picked: otherwise it starts as a new session there would, or the
        // session continues on its own model. Continuing, the session switches to it.
        var settings: Companion.SettingsRequest?
        if !picks.isEmpty, let options {
            let open = options.openModel
            settings = .init(backend: options.backend, model: open == nil ? options.model : nil, effort: open == nil ? options.effort : nil, openModel: open)
        }
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        await desk.start(request, continuing: continued, settings: settings, title: name.isEmpty || name == request.text ? nil : name)
    }
}

/// Start: the place (Change picks another), the agent, model and effort, then "Continue in"
/// sessions already there doing the same work, or a new session. Start sends the choice.
struct DeskStartPopover: View {
    @State var step: DeskStartStep
    let done: () -> Void
    @State private var changingPlace = false
    /// Which provider's models the model menu lists; nil: the one in use.
    @State private var browsing: String?

    private var placeKey: String { step.place.map { "\($0.kind)|\($0.id?.uuidString ?? $0.name)" } ?? "" }

    var body: some View {
        Group {
            if changingPlace {
                DeskPlacePicker(request: step.request, desk: step.desk) { changingPlace = false }
            } else {
                content.frame(width: 400)
            }
        }
        .task(id: placeKey) { browsing = nil; await step.load() }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Start").font(.headline)
                // Its name: the task and its new thread take it (Shelby, November 24).
                TextField("Name", text: Binding(get: { step.title }, set: { step.title = $0 }), axis: .vertical)
                    .textFieldStyle(.roundedBorder).lineLimit(1...3)
                    .deskFrame("startName")
            }
            if let place = step.place {
                HStack(spacing: 8) {
                    Image(systemName: DeskText.icon(place: place)).foregroundStyle(.secondary).frame(width: 18)
                    Text(place.name).font(.body.weight(.medium)).lineLimit(1)
                    Spacer(minLength: 8)
                    Button("Change") { changingPlace = true }.controlSize(.small)
                        .deskFrame("startChange")
                }
            }
            modelChoice
            threadChoices
            if step.threads?.isEmpty != false, step.place?.kind == "project" {
                Label(step.newDetail, systemImage: "arrow.triangle.branch").font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let note = step.continueNote {
                Text(note).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    .deskFrame("startContinueNote")
            }
            HStack {
                if !step.loaded { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel", action: done).keyboardShortcut(.cancelAction)
                Button(step.continuing == nil ? "Start" : "Continue") {
                    let step = step
                    done()
                    Task { await step.start() }
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.accent)
                .disabled(!step.loaded || step.blocked)
                .deskFrame("startConfirm")
            }
        }
        .padding(14)
    }

    /// Continue in each session in this place (with search across all open sessions), or a new session.
    @ViewBuilder private var threadChoices: some View {
        if let threads = step.threads, !threads.isEmpty {
            let shown = step.visibleThreads
            let searching = !step.threadSearch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            VStack(alignment: .leading, spacing: 6) {
                Text("Already in \(step.place?.name ?? "this place")").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").font(.caption).foregroundStyle(.secondary)
                    TextField("Search \(threads.count) session\(threads.count == 1 ? "" : "s")\u{2026}",
                              text: Binding(get: { step.threadSearch }, set: { step.threadSearch = $0 }))
                        .textFieldStyle(.plain)
                        .font(.callout)
                        .accessibilityIdentifier("desk-start-thread-search")
                    if !step.threadSearch.isEmpty {
                        Button { step.threadSearch = "" } label: {
                            Image(systemName: "xmark.circle.fill").font(.caption).foregroundStyle(.secondary)
                        }.buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 8).padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.06)))
                .deskFrame("startThreadSearch")

                if shown.isEmpty, searching {
                    Text("No matching sessions in \(step.place?.name ?? "this place").")
                        .font(.caption).foregroundStyle(.secondary)
                        .padding(.horizontal, 6).padding(.vertical, 4)
                } else if shown.count > 5 {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(shown) { threadRow($0) }
                        }
                    }
                    .frame(maxHeight: 220)
                } else {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(shown) { threadRow($0) }
                    }
                }
                DeskStartChoice(title: step.newTitle, detail: step.newDetail, selected: step.continuing == nil) { Task { await step.choose(nil) } }
                    .deskFrame("thread:new")
            }
        }
    }

    private func threadRow(_ thread: Companion.DeskThread) -> some View {
        DeskStartChoice(title: "Continue in \(thread.title)",
                        detail: [thread.task.map { "Its task \u{201C}\($0)\u{201D} goes back to To do" },
                                 thread.isRunning ? "Working now; it goes next" : nil, thread.settings].compactMap { $0 }.joined(separator: " \u{00B7} "),
                        selected: step.continuing == thread.id) { Task { await step.choose(thread.id) } }
            .deskFrame("thread:\(thread.id)")
    }

    /// The provider, then its models in a menu, as the phone has them.
    @ViewBuilder private var modelChoice: some View {
        if let options = step.options {
            let shown = browsing ?? step.provider
            let models = step.models(of: shown)
            let current = shown == step.provider ? models.first { $0.id == (options.openModel ?? options.model) } : nil
            VStack(alignment: .leading, spacing: 6) {
                Picker("Provider", selection: Binding(get: { shown }, set: { browsing = $0 == step.provider ? nil : $0 })) {
                    Text("Claude").tag("claude")
                    Text("Codex").tag("codex")
                    if options.geminiModels != nil { Text("Gemini").tag("gemini") }
                    if options.openModels != nil { Text("Open models").tag("open") }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .deskFrame("startProvider")
                Picker("Model", selection: Binding(get: { current?.id }, set: { id in
                    guard let id else { return }
                    let change = step.change(picking: id, of: shown)
                    browsing = nil
                    Task { await step.pick(change) }
                })) {
                    if current == nil { Text("Choose a model").tag(String?.none) }
                    ForEach(models) { Text($0.name).tag(Optional($0.id)) }
                }
                .pickerStyle(.menu)
                .disabled(models.isEmpty)
                .deskFrame("startModel")
                if let detail = current?.detail, !detail.isEmpty {
                    Text(detail).font(.caption).foregroundStyle(.secondary)
                } else if current == nil, shown != step.provider {
                    Text("Picking one switches to \(shown == "open" ? "an open model" : Backend.label(shown)).").font(.caption).foregroundStyle(.secondary)
                }
                if shown == step.provider, options.openModel == nil, let model = current, !model.efforts.isEmpty {
                    Picker("Effort", selection: Binding(get: { options.effort.isEmpty ? model.defaultEffort ?? "" : options.effort }, set: { effort in
                        Task { await step.pick(.init(effort: effort)) }
                    })) {
                        ForEach(model.efforts, id: \.self) { Text(EffortNames.label($0)).tag($0) }
                    }
                    .pickerStyle(.menu)
                    .deskFrame("startEffort")
                }
            }
        }
    }
}

/// One choice in the start step: a radio-style row.
struct DeskStartChoice: View {
    let title: String
    let detail: String
    let selected: Bool
    let choose: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: choose) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(selected ? Color.accentColor : Color.secondary).padding(.top, 1)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).lineLimit(1)
                    if !detail.isEmpty { Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 6).padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 6).fill(hovered ? Color.primary.opacity(0.07) : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// The place chip's list: every Studio and project, with what belongs in each.
struct DeskAskPlacePicker: View {
    let current: Companion.DeskPlace?
    let desk: DeskModel
    let fallbackPlaces: [Companion.DeskPlace]
    let pick: (Companion.DeskPlace?) -> Void
    @State private var filter = ""

    private var options: [Companion.DeskPlace] {
        let base = desk.places.isEmpty ? fallbackPlaces : desk.places
        return base.filter { $0.kind != "loose" && DeskText.matches($0, filter) }
    }

    var body: some View {
        let places = options
        VStack(alignment: .leading, spacing: 0) {
            Text("Tag to Hub or project").font(.headline).padding(.horizontal, 14).padding(.top, 12)
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Filter Hubs & projects", text: $filter).textFieldStyle(.plain)
            }
            .padding(7).background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 7))
            .padding(10)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if filter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Button { pick(nil) } label: {
                            HStack(alignment: .center, spacing: 10) {
                                Image(systemName: "sparkles").frame(width: 18).foregroundStyle(.secondary)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Auto-detect").font(.body.weight(.medium))
                                    Text("Let the Desk suggest a Hub or project").font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 6)
                                if current == nil { Image(systemName: "checkmark").foregroundStyle(.tint) }
                            }
                            .padding(.horizontal, 8).padding(.vertical, 6)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        Divider().padding(.vertical, 4)
                    }
                    if desk.loadingPlaces && places.isEmpty {
                        ProgressView().frame(maxWidth: .infinity).padding(24)
                    } else if places.isEmpty {
                        Text("No matching Hubs or projects").foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(24)
                    } else {
                        ForEach(places, id: \.self) { place in
                            DeskPlaceOption(place: place, selected: place.name.caseInsensitiveCompare(current?.name ?? "") == .orderedSame && (current?.id == nil || place.id == current?.id)) {
                                pick(place)
                            }
                        }
                    }
                }
                .padding(6)
            }
            .frame(maxHeight: 380)
        }
        .frame(width: 360)
        .task { await desk.loadPlaces() }
    }
}

struct DeskPlacePicker: View {
    let request: Companion.DeskRequest
    let desk: DeskModel
    let done: () -> Void
    @State private var filter = ""

    var body: some View {
        let current = desk.place(for: request)
        let places = desk.placeOptions.filter { DeskText.matches($0, filter) }
        VStack(alignment: .leading, spacing: 0) {
            Text("Where should this go?").font(.headline).padding(.horizontal, 14).padding(.top, 12)
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Filter places", text: $filter).textFieldStyle(.plain)
            }
            .padding(7).background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 7))
            .padding(10)
            Divider()
            if desk.loadingPlaces && desk.places.isEmpty {
                ProgressView().frame(maxWidth: .infinity).padding(24)
            } else if places.isEmpty {
                Text("No matching places").foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(24)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(places, id: \.self) { place in
                            DeskPlaceOption(place: place, selected: place == current) {
                                desk.choose(place, for: request)
                                Task { await desk.persistPlace(place, for: request.id) }
                                done()
                            }
                        }
                    }
                    .padding(6)
                }
                .frame(maxHeight: 380)
            }
        }
        .frame(width: 380)
        .task { await desk.loadPlaces() }
    }
}

struct DeskPlaceOption: View {
    let place: Companion.DeskPlace
    let selected: Bool
    let choose: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: choose) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: DeskText.icon(place: place)).frame(width: 18).foregroundStyle(.secondary).padding(.top, 2)
                VStack(alignment: .leading, spacing: 2) {
                    Text(place.name).font(.body.weight(.medium)).lineLimit(1)
                    if let detail = DeskText.detailLine(place.detail) {
                        Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
                Spacer(minLength: 6)
                if selected { Image(systemName: "checkmark").foregroundStyle(.tint) }
            }
            .padding(.horizontal, 8).padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 6).fill(hovered ? Color.primary.opacity(0.08) : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

// MARK: - Tasks (plans/work-threads.md)

/// What a card's thread is doing, as its task says it, when that says more than its name.
struct DeskTaskText: View {
    let text: String?
    let title: String
    let subtitle: String?
    var quiet = false

    var body: some View {
        if let text, ![title, subtitle].contains(where: { $0?.caseInsensitiveCompare(text) == .orderedSame }) {
            Label { Text(text).lineLimit(2) } icon: { Image(systemName: "checklist") }
                .font(quiet ? .caption : .subheadline).foregroundStyle(Color.metadata)
        }
    }
}

/// Under a Needs you card: its task, or that it isn't one, with Make this a task.
struct DeskTaskLine: View {
    let chatID: UUID
    let task: UUID?
    let text: String?
    let desk: DeskModel

    var body: some View {
        if desk.hasTasks {
            HStack(spacing: 6) {
                if let text, task != nil {
                    Label { Text(text).lineLimit(1) } icon: { Image(systemName: "checklist") }
                        .font(.caption).foregroundStyle(Color.metadata)
                } else {
                    Text("Not a task").font(.caption).foregroundStyle(Color.metadata)
                    Button("Make this a task") { Task { await desk.makeTask(chatID) } }
                        .buttonStyle(.link).font(.caption)
                        .disabled(desk.tasking.contains(chatID))
                        .help("Put this thread on the board as a task, so it moves across it until you mark it complete")
                        .deskFrame("makeTask:\(chatID)")
                }
                Spacer(minLength: 0)
            }
        }
    }
}

/// A card's menu: Edit Goal, Hold, Unlink its task, or Make this a task.
struct DeskTaskMenuItems: View {
    let chatID: UUID
    let task: UUID?
    var taskTitle: String = "Task"
    var goal: String? = nil
    let desk: DeskModel
    var canHoldHere = true

    var body: some View {
        if desk.hasTasks {
            if let task {
                Button(goal == nil ? "Set Goal…" : "Edit Goal…", systemImage: "target") {
                    desk.editingGoal = .init(id: task, title: taskTitle, goal: goal ?? "")
                }
                if desk.canHold && canHoldHere {
                    Button("Waiting for response", systemImage: "ellipsis.bubble") { Task { await desk.hold(task, waiting: true) } }
                    Button("Put on hold", systemImage: "pause.circle") { Task { await desk.hold(task) } }
                }
                Button("Unlink Task", systemImage: "link.badge.plus") { Task { await desk.unlink(task) } }
            } else {
                Button("Make This a Task", systemImage: "checklist") { Task { await desk.makeTask(chatID) } }
            }
        }
    }
}

/// A To do card's Link: every thread already in its place, best matches first; picking one
/// links the task to it. One carrying another task asks first (that task goes back to To do).
struct DeskLinkPopover: View {
    let request: Companion.DeskRequest
    let place: Companion.DeskPlace
    let desk: DeskModel
    let done: () -> Void
    @State private var threads: [Companion.DeskThread]?
    /// A thread carrying another task, waiting for Link Anyway.
    @State private var confirming: Companion.DeskThread?
    @State private var search = ""
    @FocusState private var searching: Bool

    /// Threads whose name or task has every word typed.
    private func matching(_ threads: [Companion.DeskThread]) -> [Companion.DeskThread] {
        let words = search.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return threads }
        return threads.filter { thread in
            let text = thread.title + " " + (thread.task ?? "")
            return words.allSatisfy { text.localizedStandardContains($0) }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Link a thread").font(.headline)
                Text("In \(place.name). This task moves with the thread you pick.").font(.caption).foregroundStyle(.secondary)
            }
            if let threads {
                if threads.isEmpty {
                    Text("No threads in \(place.name) yet.").foregroundStyle(.secondary).padding(.vertical, 8)
                } else {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                        TextField("Search threads", text: $search).textFieldStyle(.plain).focused($searching)
                            .accessibilityLabel("Search threads")
                        if !search.isEmpty {
                            Button { search = "" } label: { Image(systemName: "xmark.circle.fill") }
                                .buttonStyle(.borderless).foregroundStyle(.secondary).accessibilityLabel("Clear search")
                        }
                    }
                    .padding(7).background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 7))
                    .deskFrame("linkSearch")
                    let shown = matching(threads)
                    if shown.isEmpty {
                        Text("No threads match \u{201C}\(search)\u{201D}.").font(.callout).foregroundStyle(.secondary).padding(.vertical, 8)
                    }
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(shown) { thread in
                                DeskStartChoice(title: thread.title,
                                                detail: [thread.match == "clear" ? "Best match" : thread.match == "possible" ? "Similar work" : nil,
                                                         thread.task.map { "Has a task: \($0)" }, thread.isRunning ? "Working now" : nil]
                                                    .compactMap { $0 }.joined(separator: " \u{00B7} "),
                                                selected: confirming?.id == thread.id) { pick(thread) }
                                    .deskFrame("linkThread:\(thread.id)")
                            }
                        }
                    }
                    // Room for at least five threads at a time (each row is about 48 points);
                    // a popover otherwise squeezes the list to a row or two.
                    .frame(height: CGFloat(min(max(matching(threads).count, 1), 7)) * 50)
                    .deskFrame("linkList")
                }
            } else {
                ProgressView().frame(maxWidth: .infinity).padding(16)
            }
            if let confirming {
                VStack(alignment: .leading, spacing: 6) {
                    Text("\u{201C}\(confirming.title)\u{201D} already carries a task\(confirming.task.map { ": \u{201C}\($0)\u{201D}" } ?? ""). Linking this one sends that back to To do.")
                        .font(.caption).fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Spacer()
                        Button("Cancel") { self.confirming = nil }
                        Button("Link Anyway") { link(confirming, replace: true) }.buttonStyle(.accent)
                            .deskFrame("linkAnyway")
                    }
                }
                .padding(8).background(Color.attention.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            }
        }
        .padding(14)
        .frame(width: 400)
        .task { threads = await desk.allThreads(for: request, in: place); searching = true }
    }

    private func pick(_ thread: Companion.DeskThread) {
        if thread.task != nil { confirming = thread } else { link(thread, replace: false) }
    }

    private func link(_ thread: Companion.DeskThread, replace: Bool) {
        Task {
            if await desk.link(request.id, to: thread.id, replace: replace) { done() } else { confirming = thread }
        }
    }
}

// MARK: - Working, Review, Done

/// A session working now: unified single-box card; a click opens it.
struct DeskWorkingCard: View {
    @Environment(AppModel.self) private var model
    let item: Companion.DeskWorking
    let desk: DeskModel
    @State private var hovered = false

    var body: some View {
        let session = model.sessions.first { $0.id == item.id }
        let displayTitle = Companion.deskTitle(item.title, task: item.taskText)
        let age = ShortAge.string(since: item.since ?? session?.record.updatedAt ?? Date())
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                if let place = item.place { DeskScopeTag(name: place) }
                HStack(spacing: 4) {
                    ActivitySpinner(color: .blue).frame(width: 9, height: 9)
                    Text("Working")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.blue)
                }
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(Capsule().fill(Color.blue.opacity(0.14)))
                Spacer(minLength: 4)
                if let session {
                    SessionProviderIcon(session: session, size: 13)
                }
                Text(age.isEmpty ? "now" : age)
                    .font(.caption)
                    .foregroundStyle(Color.metadata)
                    .lineLimit(1)
            }
            Text(displayTitle)
                .font(.body.weight(.medium))
                .lineLimit(3)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let activity = item.activity, !activity.isEmpty {
                Text(activity)
                    .font(.subheadline)
                    .foregroundStyle(Color.metadata)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let goal = item.goal, !goal.isEmpty {
                DeskGoalLine(goal: goal, edit: item.task.map { id in { desk.editingGoal = .init(id: id, title: displayTitle, goal: goal) } })
                    .deskFrame("goal:\(item.id)")
            }
            DeskSourceLine(id: item.task ?? item.id, origin: item.origin, check: item.check,
                           writeBack: item.task.map { task in { Task { await desk.writeBack(task, in: model) } } })
        }
        .deskCard(fill: Color(nsColor: .controlBackgroundColor).opacity(hovered ? 0.85 : 1))
        .contentShape(Rectangle())
        .onTapGesture { desk.openWorking(item.id, in: model) }
        .onHover { hovered = $0 }
        .contextMenu {
            Button("Open Session") { desk.openWorking(item.id, in: model) }
            DeskTaskMenuItems(chatID: item.id, task: item.task, taskTitle: displayTitle, goal: item.goal, desk: desk, canHoldHere: false)
        }
        .help("\(displayTitle) is working. Click to open it.")
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(displayTitle), working\(item.activity.map { ": " + $0 } ?? "")")
        .deskFrame("workingOpen:\(item.id)")
        .deskFrame("working:\(item.id)")
    }
}

/// An active ongoing task: unified single-box card matching To do / Waiting / Done.
/// Click the card body to open the session; ✓ marks complete; ··· holds Waiting / Sync / Silence.
struct DeskReadyRow: View {
    @Environment(AppModel.self) private var model
    let item: Companion.DeskReady
    let desk: DeskModel
    @State private var hovered = false

    var body: some View {
        let session = model.sessions.first { $0.id == item.id }
        let displayTitle = Companion.deskTitle(item.title, task: item.taskText)
        let age = ShortAge.string(since: session?.record.updatedAt ?? item.finishedAt)
        let summary = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
        VStack(alignment: .leading, spacing: 8) {
            Button { desk.open(item.id, in: model) } label: {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        if let place = item.place { DeskScopeTag(name: place) }
                        Spacer(minLength: 4)
                        if let session {
                            SessionProviderIcon(session: session, size: 13)
                        }
                        Text(age.isEmpty ? "now" : age)
                            .font(.caption)
                            .foregroundStyle(Color.metadata)
                            .lineLimit(1)
                    }
                    Text(displayTitle)
                        .font(.body.weight(.medium))
                        .lineLimit(3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if !summary.isEmpty && summary.caseInsensitiveCompare(displayTitle) != .orderedSame {
                        Text(summary)
                            .font(.subheadline)
                            .foregroundStyle(Color.metadata)
                            .lineLimit(2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .deskFrame("readyOpen:\(item.id)")

            if let draftTitle = item.draftTitle ?? session?.items.last(where: { $0.kind == .assistant && $0.phase == .final }).flatMap({ DeskStore.draftSummary(in: $0.text) }),
               !draftTitle.isEmpty {
                DeskDraftReadyPill(title: draftTitle)
            }
            if let reason = item.suggestedDoneReason, !reason.isEmpty {
                DeskSuggestDoneBanner(reason: reason) { Task { await desk.complete(item) } }
            }
            DeskSourceLine(id: item.task ?? item.id, origin: item.origin, check: item.check,
                           writeBack: item.task.map { task in { Task { await desk.writeBack(task, in: model) } } })

            HStack(spacing: 6) {
                Menu {
                    Button("Open Session", systemImage: "arrow.up.forward.square") { desk.open(item.id, in: model) }
                    if desk.canHold, let task = item.task {
                        Button("Waiting for response", systemImage: "ellipsis.bubble") { Task { await desk.hold(task, waiting: true) } }
                        Button("Move to Waiting", systemImage: "clock") { Task { await desk.hold(task) } }
                    }
                    Button("Sync Updates", systemImage: "arrow.triangle.2.circlepath") { Task { await desk.syncTask(item.task ?? item.id, in: model) } }
                    if let task = item.task {
                        Button(item.goal == nil ? "Set Goal…" : "Edit Goal…", systemImage: "target") {
                            desk.editingGoal = .init(id: task, title: displayTitle, goal: item.goal ?? "")
                        }
                        Button("Unlink Task", systemImage: "link.badge.plus") { Task { await desk.unlink(task) } }
                    }
                    if desk.canSilence {
                        Divider()
                        Button("Silence", systemImage: "bell.slash") { Task { await desk.silence(item) } }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.metadata)
                        .frame(width: 24, height: 22)
                        .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("More actions (Waiting, Sync, Goal, Silence)")
                .deskFrame("readyMenu:\(item.id)")

                Spacer(minLength: 0)

                Button { Task { await desk.complete(item) } } label: {
                    Image(systemName: "checkmark").font(.caption.weight(.bold)).foregroundStyle(.white)
                        .frame(width: 30, height: 22)
                        .background(Capsule().fill(desk.canSilence ? Color.green : Color.green.opacity(0.4)))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Complete")
                .disabled(!desk.canSilence)
                .help("Mark done (archives the session; Reopen brings it back from Done)")
                .deskFrame("complete:\(item.id)")
            }
            .padding(.top, 2)
        }
        .deskCard(fill: Color(nsColor: .controlBackgroundColor).opacity(hovered ? 0.85 : 1))
        .onHover { hovered = $0 }
        .contextMenu {
            Button("Open Session") { desk.open(item.id, in: model) }
            Button("Sync Updates", systemImage: "arrow.triangle.2.circlepath") { Task { await desk.syncTask(item.task ?? item.id, in: model) } }
            if desk.canSilence {
                Button("Mark Complete", systemImage: "checkmark.circle") { Task { await desk.complete(item) } }
                DeskTaskMenuItems(chatID: item.id, task: item.task, taskTitle: displayTitle, goal: item.goal, desk: desk)
                Divider()
                Button("Silence", systemImage: "bell.slash") { Task { await desk.silence(item) } }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(displayTitle), ready")
        .accessibilityAction(named: "Mark Complete") { Task { await desk.complete(item) } }
        .deskFrame("ready:\(item.id)")
    }
}

/// Subtle badge on a Ready card showing that a copy-ready email or message draft is waiting inside.
private struct DeskDraftReadyPill: View {
    let title: String
    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "envelope.fill")
                .font(.caption2.weight(.semibold))
            Text(title)
                .font(.caption.weight(.medium))
                .lineLimit(1)
        }
        .foregroundStyle(.teal)
        .padding(.horizontal, 8)
        .padding(.vertical, 3.5)
        .background(Capsule().fill(Color.teal.opacity(0.13)))
        .overlay(Capsule().strokeBorder(Color.teal.opacity(0.32), lineWidth: 0.75))
    }
}

/// A task completed this week: unified compact card; Reopen brings it back.
struct DeskDoneRow: View {
    @Environment(AppModel.self) private var model
    let item: Companion.DeskDone
    let desk: DeskModel

    var body: some View {
        let age = ShortAge.string(since: item.completedAt)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                if let place = item.place { DeskScopeTag(name: place) }
                Text(age.isEmpty ? "now" : age)
                    .font(.caption)
                    .foregroundStyle(Color.metadata)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button("Reopen") { Task { await desk.reopen(item) } }
                    .controlSize(.small)
                    .disabled(!desk.canSilence || desk.reopening.contains(item.id) || desk.dismissingDone.contains(item.id))
                    .help("Unarchive the session and reopen its task")
                    .deskFrame("reopen:\(item.id)")
                Button { Task { await desk.dismissDone(item) } } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .foregroundStyle(Color.metadata)
                .disabled(!desk.canSilence || desk.reopening.contains(item.id) || desk.dismissingDone.contains(item.id))
                .help("Dismiss from Done — keeps the archived session")
                .accessibilityLabel("Dismiss")
                .deskFrame("dismissDone:\(item.id)")
            }
            Text(item.title)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(Color.metadata)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
            DeskSourceLine(id: item.task ?? item.id, origin: item.origin, check: item.check,
                           writeBack: item.task.map { task in { Task { await desk.writeBack(task, in: model) } } })
        }
        .deskCard(fill: Color.primary.opacity(0.03), stroke: Color.primary.opacity(0.07))
        .contextMenu {
            Button("Reopen", systemImage: "arrow.uturn.backward") { Task { await desk.reopen(item) } }
                .disabled(!desk.canSilence)
            Button("Dismiss from Done", systemImage: "xmark") { Task { await desk.dismissDone(item) } }
                .disabled(!desk.canSilence)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(item.title), completed")
        .accessibilityAction(named: "Dismiss") { Task { await desk.dismissDone(item) } }
        .deskFrame("done:\(item.id)")
    }
}


/// What a finished thread made or points to, under its Review card: files and images open in
/// their app (Quick Look-able), links in the browser.
struct DeskAssetLinks: View {
    let assets: [Companion.DeskAsset]

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(assets, id: \.self) { asset in
                Button { open(asset) } label: {
                    Label(asset.title, systemImage: asset.kind == "image" ? "photo" : asset.kind == "link" ? "link" : "doc")
                        .font(.subheadline).lineLimit(1).truncationMode(.middle)
                }
                .buttonStyle(.link)
                .help(asset.path ?? asset.url ?? "")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("What it made")
    }

    private func open(_ asset: Companion.DeskAsset) {
        if let path = asset.path { NSWorkspace.shared.open(URL(fileURLWithPath: path)) }
        else if let link = asset.url.flatMap(URL.init(string:)) { NSWorkspace.shared.open(link) }
    }
}

/// Where a task came from (plans/source-linked-tasks.md): a ClickUp or email badge (a click opens
/// it), and in amber what disagrees with the board, with the offers: the change in the source
/// (an agent makes it; nothing changes there without this tap) and moving the task to match.
struct DeskSourceLine: View {
    let id: UUID
    let origin: Companion.DeskOrigin?
    let check: Companion.DeskOriginCheck?
    var matchLabel: String? = nil
    var match: (() -> Void)? = nil
    var writeBack: (() -> Void)? = nil

    var body: some View {
        if let origin {
            VStack(alignment: .leading, spacing: 6) {
                // Only show the source status pill once an actual status is known (never "Not checked yet").
                HStack(spacing: 8) {
                    if let status = origin.status, !status.isEmpty {
                        Text(origin.statusText)
                            .font(.caption2.weight(.semibold)).lineLimit(1)
                            .padding(.horizontal, 7).padding(.vertical, 2)
                            .foregroundStyle(DeskSourceText.color(origin.statusTone))
                            .background(DeskSourceText.color(origin.statusTone).opacity(0.16), in: Capsule())
                            .help(origin.checkedAt.map { "\(origin.sourceName) status, checked \(DeskText.ago($0))" } ?? "Check for updates on the Desk reads its status from \(origin.sourceName)")
                            .accessibilityLabel("\(origin.sourceName) status: \(origin.statusText)")
                            .deskFrame("sourceStatus:\(id)")
                    }
                    Button { origin.url.flatMap(URL.init(string:)).map { _ = NSWorkspace.shared.open($0) } } label: {
                        HStack(spacing: 4) {
                            Image(systemName: origin.kind == "email" ? "envelope" : "checklist")
                            Text(origin.linkText).lineLimit(1).truncationMode(.middle)
                            if origin.url != nil { Image(systemName: "arrow.up.right").font(.caption2.weight(.semibold)) }
                        }
                        .font(.caption.weight(.medium))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(origin.url == nil ? Color.metadata : Color.accentColor)
                    .disabled(origin.url == nil)
                    .help(DeskSourceText.help(origin))
                    .accessibilityLabel("\(origin.sourceName): \(origin.linkText)")
                    .deskFrame("source:\(id)")
                }
                if let check {
                    Label(check.warning, systemImage: "exclamationmark.triangle.fill")
                        .font(.subheadline.weight(.medium)).foregroundStyle(Color.attention)
                        .fixedSize(horizontal: false, vertical: true)
                        .deskFrame("sourceWarning:\(id)")
                    HStack(spacing: 8) {
                        if let offer = check.writeBack, let writeBack {
                            Button(offer, action: writeBack)
                                .controlSize(.small)
                                .help("Asks an agent to do this with its connector. Nothing changes in \(origin.kind == "email" ? "your email" : "ClickUp") until it does; an email is only drafted.")
                                .deskFrame("writeBack:\(id)")
                        }
                        if check.match == "done", let match, let matchLabel {
                            Button(matchLabel, action: match)
                                .controlSize(.small)
                                .help("Move it to Done here, to match its source")
                                .deskFrame("match:\(id)")
                        }
                    }
                }
            }
            .padding(.top, 2)
        }
    }
}

enum DeskSourceText {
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

    static func help(_ origin: Companion.DeskOrigin) -> String {
        let checked = origin.checkedAt.map { " Checked \($0.formatted(.relative(presentation: .named)))." } ?? " Not checked yet."
        return (origin.url.map { "Open \($0)." } ?? "\(origin.kind == "email" ? "Message" : "Task") id \(origin.id).") + checked
    }
}

/// The rubric's answer on a To do card (plans/desk-confidence.md): Yes, an agent can finish it
/// without you (it starts by itself), or what needs you.
struct DeskConfidenceLine: View {
    let confidence: Companion.DeskConfidence

    var body: some View {
        Label {
            Text(confidence.canRunAlone ? "Can run without you" : "Needs you").fontWeight(.semibold)
                + Text(" \u{00B7} " + confidence.reason)
        } icon: {
            Image(systemName: confidence.canRunAlone ? "checkmark.seal.fill" : "person.fill.questionmark")
                .foregroundStyle(confidence.canRunAlone ? Color.green : Color.attention)
        }
        .font(.subheadline)
        .foregroundStyle(Color.metadata)
        .fixedSize(horizontal: false, vertical: true)
        .help(confidence.canRunAlone
              ? "Scored Yes\(confidence.by.map { " by \($0)" } ?? ""): it starts by itself when it has a place (Settings \u{2192} Background service)."
              : "Scored No\(confidence.by.map { " by \($0)" } ?? ""): it waits for you.")
    }
}

/// On a card whose task started by itself because it scored Yes.
struct DeskAutoStartedTag: View {
    var body: some View {
        Label("Started automatically", systemImage: "bolt.fill")
            .font(.caption.weight(.medium)).foregroundStyle(Color.metadata)
            .help("Its task was scored able to run without you, so it started by itself. Open it to check on it or stop it.")
    }
}

/// A Desk card's title as its accordion header: a click opens or closes the rest of the card.
/// `mark`: a small purple symbol after the chevron (a held card waiting for a response).
struct DeskCardTitle: View {
    let title: String
    let expanded: Bool
    var mark: String? = nil
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(Color.metadata)
                    .rotationEffect(.degrees(expanded ? 90 : 0))
                if let mark { Image(systemName: mark).font(.caption).foregroundStyle(.purple) }
                // The whole title, on as many lines as it takes: never cut with an ellipsis.
                Text(title).font(.headline).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(expanded ? "Hide the details" : "Show the details")
        .accessibilityLabel(title)
        .accessibilityValue(expanded ? "Expanded" : "Collapsed")
    }
}

/// A waiting task: unified single-box card; clicking opens & resumes it, Resume moves it back to Active.
struct DeskHeldRow: View {
    @Environment(AppModel.self) private var model
    let item: Companion.DeskHeld
    let desk: DeskModel
    @State private var hovered = false

    var body: some View {
        let session = item.chatID.flatMap { chat in model.sessions.first { $0.id == chat } }
        let age = ShortAge.string(since: session?.record.updatedAt ?? item.heldAt)
        let note = item.note?.trimmingCharacters(in: .whitespacesAndNewlines)
        VStack(alignment: .leading, spacing: 8) {
            Button {
                Task {
                    await desk.hold(item.id, resume: true)
                    if let chat = item.chatID { desk.open(chat, in: model) }
                }
            } label: {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        if let place = item.place { DeskScopeTag(name: place) }
                        if item.isWaitingForResponse {
                            Label("Reply", systemImage: "ellipsis.bubble")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.purple)
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(Capsule().fill(Color.purple.opacity(0.14)))
                                .deskFrame("heldLabel:\(item.id)")
                        }
                        Spacer(minLength: 4)
                        if let session {
                            SessionProviderIcon(session: session, size: 13)
                        }
                        Text(age.isEmpty ? "now" : age)
                            .font(.caption)
                            .foregroundStyle(Color.metadata)
                            .lineLimit(1)
                    }
                    Text(item.text)
                        .font(.body.weight(.medium))
                        .lineLimit(3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if let note, !note.isEmpty, note.caseInsensitiveCompare(item.text) != .orderedSame {
                        Text(note)
                            .font(.subheadline)
                            .foregroundStyle(Color.metadata)
                            .lineLimit(2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(item.chatID == nil ? "Resume task" : "Resume and open session")

            if let reason = item.suggestedDoneReason, !reason.isEmpty {
                DeskSuggestDoneBanner(reason: reason) {
                    Task {
                        if let chat = item.chatID {
                            await desk.completeChat(chat)
                        } else {
                            await desk.markDone(item.id)
                        }
                    }
                }
            }

            HStack(spacing: 6) {
                Button("Resume") {
                    Task { await desk.hold(item.id, resume: true) }
                }
                .controlSize(.small)
                .help("Resume task without opening")
                .deskFrame("resume:\(item.id)")

                Menu {
                    if let chat = item.chatID {
                        Button("Open Session", systemImage: "arrow.up.forward.square") {
                            Task {
                                await desk.hold(item.id, resume: true)
                                desk.open(chat, in: model)
                            }
                        }
                    }
                    Button("Sync Updates", systemImage: "arrow.triangle.2.circlepath") { Task { await desk.syncTask(item.id, in: model) } }
                    Button(item.goal == nil ? "Set Goal…" : "Edit Goal…", systemImage: "target") {
                        desk.editingGoal = .init(id: item.id, title: item.text, goal: item.goal ?? "")
                    }
                    if item.isWaitingForResponse {
                        Button("Mark as Paused", systemImage: "pause.circle") { Task { await desk.hold(item.id) } }
                    } else {
                        Button("Waiting for Response", systemImage: "ellipsis.bubble") { Task { await desk.hold(item.id, waiting: true) } }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.metadata)
                        .frame(width: 24, height: 22)
                        .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("More actions")

                Spacer(minLength: 0)

                Button {
                    Task {
                        if let chat = item.chatID {
                            await desk.completeChat(chat)
                        } else {
                            await desk.markDone(item.id)
                        }
                    }
                } label: {
                    Image(systemName: "checkmark").font(.caption.weight(.bold)).foregroundStyle(.white)
                        .frame(width: 30, height: 22)
                        .background(Capsule().fill(Color.green))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Mark Done")
                .help("Mark done")
            }
            .padding(.top, 2)
        }
        .deskCard(fill: Color(nsColor: .controlBackgroundColor).opacity(hovered ? 0.85 : 1))
        .onHover { hovered = $0 }
        .contextMenu {
            Button(item.goal == nil ? "Set Goal…" : "Edit Goal…", systemImage: "target") {
                desk.editingGoal = .init(id: item.id, title: item.text, goal: item.goal ?? "")
            }
            Button("Sync Updates", systemImage: "arrow.triangle.2.circlepath") { Task { await desk.syncTask(item.id, in: model) } }
            Button("Resume Without Opening", systemImage: "play.circle") { Task { await desk.hold(item.id, resume: true) } }
            if item.isWaitingForResponse {
                Button("Mark as Paused", systemImage: "pause.circle") { Task { await desk.hold(item.id) } }
            } else {
                Button("Waiting for Response", systemImage: "ellipsis.bubble") { Task { await desk.hold(item.id, waiting: true) } }
            }
            if item.chatID == nil {
                Divider()
                Menu("Tag Hub or Project", systemImage: "tag") {
                    ForEach(desk.places.filter { $0.kind != "loose" }, id: \.self) { place in
                        Button {
                            Task { await desk.persistPlace(place, for: item.id) }
                        } label: {
                            Label(place.name, systemImage: DeskText.icon(place: place))
                        }
                    }
                }
                Button("Mark Done", systemImage: "checkmark.circle") { Task { await desk.markDone(item.id) } }
            }
        }
        .disabled(desk.busy.contains(item.id))
        .accessibilityElement(children: .contain)
        .deskFrame("held:\(item.id)")
    }
}

/// Combined goal line on a Desk card (what Shelby & the agent are working toward together).
struct DeskGoalLine: View {
    let goal: String
    var quiet = false
    var edit: (() -> Void)? = nil

    var body: some View {
        let label = HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "target")
                .font(.caption.weight(.semibold))
                .foregroundStyle(quiet ? Color.metadata : Color.accentColor)
            Text("Goal: \(goal)")
                .font(.subheadline)
                .foregroundStyle(quiet ? Color.metadata : Color.primary.opacity(0.88))
                .lineLimit(3)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 8).padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 7)
                .fill(quiet ? Color.primary.opacity(0.03) : Color.accentColor.opacity(0.08))
        )
        if let edit {
            Button(action: edit) { label }
                .buttonStyle(.plain)
                .help("Combined goal for this task. Click to edit.")
        } else {
            label
        }
    }
}

/// Sheet for defining or updating a task's combined goal on the Mac Desk.
struct DeskGoalEditorSheet: View {
    let title: String
    let initial: String
    let save: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Combined Goal", systemImage: "target").font(.headline)
            Text(title).font(.callout).foregroundStyle(.secondary).lineLimit(2)
            Text("Define what done looks like together for this task (not an autonomous agent prompt).")
                .font(.caption).foregroundStyle(.secondary)
            TextEditor(text: $text)
                .font(.body)
                .frame(minHeight: 84, maxHeight: 140)
                .padding(4)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .textBackgroundColor)))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.primary.opacity(0.14)))
                .focused($focused)
            HStack {
                if !initial.isEmpty {
                    Button("Clear Goal", role: .destructive) { save(""); dismiss() }
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") { save(text); dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 420)
        .onAppear { text = initial; focused = true }
    }
}

/// The always-on Desk's second line, shared wording with the phone's.
enum DeskWatchText {
    static func detail(_ watch: Companion.DeskWatch) -> String {
        var extra: [String] = []
        if watch.running || watch.pending > 0 { extra.append(watch.running ? "Updating the Desk…" : "\(watch.pending) waiting") }
        extra.append("\(watch.changesToday) change\(watch.changesToday == 1 ? "" : "s") today")
        if let next = watch.nextDigest {
            extra.append("digest " + (Calendar.current.isDateInToday(next) ? next.formatted(date: .omitted, time: .shortened)
                                       : next.formatted(.dateTime.weekday(.abbreviated).hour().minute())))
        }
        return extra.joined(separator: " · ")
    }
}

// MARK: - Desk Agents UI

struct DeskAgentMetaLine: View {
    let name: String
    let note: String?
    let at: Date?

    var body: some View {
        let parts = [name, note.flatMap { $0.isEmpty ? nil : DeskStore.short($0, limit: 80) }, at.map { DeskText.ago($0) }].compactMap { $0 }
        Label(parts.joined(separator: " \u{00B7} "), systemImage: "person.crop.circle")
            .font(.caption2)
            .foregroundStyle(Color.metadata)
            .lineLimit(2)
    }
}

struct DeskSuggestDoneBanner: View {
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
        .padding(.horizontal, 8).padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.green.opacity(0.12)))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.green.opacity(0.35), lineWidth: 1))
    }
}
