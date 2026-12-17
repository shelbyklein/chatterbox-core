import SwiftUI

/// The tone button in the toolbar: the current tone's name, with the three to pick from.
struct ToneMenu: View {
    let session: ChatSession
    /// Just the tone's icon, for the session's button column.
    var iconOnly = false

    var body: some View {
        let current = session.record.personality
        Menu {
            Picker("Tone", selection: Binding(get: { current }, set: session.setPersonality)) {
                ForEach(Personality.allCases) { tone in
                    Label(tone.label, systemImage: Self.icon(tone)).tag(tone)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            if iconOnly { Image(systemName: Self.icon(current)) } else { ToolbarLabel(current.label, systemImage: Self.icon(current)) }
        }
        .modifier(SideIcon.MenuStyle(enabled: iconOnly))
        .help("Tone: \(current.label). Changes apply from your next message.")
    }

    static func icon(_ tone: Personality) -> String {
        switch tone {
        case .friendly: "face.smiling"
        case .pragmatic: "wrench.and.screwdriver"
        case .neutral: "circle.dashed"
        }
    }
}


/// User notes live separately from agent transcripts and message drafts.
struct PinnedNote: Codable, Identifiable, Equatable {
    var id = UUID()
    var text: String
    var createdAt = Date()
}

@MainActor @Observable final class PinnedNotesStore {
    static let shared = PinnedNotesStore()
    private let defaults: UserDefaults
    private(set) var notes: [String: [PinnedNote]]
    private(set) var drafts: [String: String]
    @ObservationIgnored private var draftSaveTask: Task<Void, Never>?
    @ObservationIgnored private var draftDirty = false
    init(defaults: UserDefaults = AppPreferences.defaults) {
        self.defaults = defaults
        notes = defaults.data(forKey: "macPinnedNotes").flatMap { try? JSONDecoder().decode([String: [PinnedNote]].self, from: $0) } ?? [:]
        drafts = defaults.dictionary(forKey: "macPinnedNoteDrafts") as? [String: String] ?? [:]
    }
    static func scope(for record: ConversationRecord) -> String {
        if let folder = record.worktreeOf ?? record.sidechatProjectFolder ?? record.projectFolder {
            return "project:" + AppModel.normalize(folder)
        }
        return "chat:" + record.id.uuidString
    }
    func setDraft(_ text: String, for scope: String) {
        let next: String? = text.isEmpty ? nil : text
        guard drafts[scope] != next else { return }
        drafts[scope] = next
        draftDirty = true
        draftSaveTask?.cancel()
        draftSaveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            self?.flushDrafts()
        }
    }
    func flushDrafts() {
        draftSaveTask?.cancel()
        draftSaveTask = nil
        guard draftDirty else { return }
        draftDirty = false
        defaults.set(drafts, forKey: "macPinnedNoteDrafts")
    }
    @discardableResult func add(for scope: String) -> Bool {
        let text = (drafts[scope] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return false }
        notes[scope, default: []].insert(PinnedNote(text: text), at: 0)
        save(); setDraft("", for: scope); flushDrafts()
        return true
    }
    func remove(_ id: UUID, for scope: String) {
        notes[scope]?.removeAll { $0.id == id }; save(); flushDrafts()
    }
    private func save() {
        if let data = try? JSONEncoder().encode(notes) { defaults.set(data, forKey: "macPinnedNotes") }
    }
}

struct ChatNotes: View {
    let scope: String
    let project: Bool
    var panelWidth: CGFloat = 280
    @State private var store = PinnedNotesStore.shared
    @Environment(\.colorScheme) private var scheme
    /// The box for a new note opens and closes as needed; the notes themselves always show.
    @AppStorage("notesComposerOpen") private var composing = true
    private var entries: [PinnedNote] { store.notes[scope] ?? [] }
    private var hasDraft: Bool { !(store.drafts[scope] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(project ? "Project notes" : "Session notes", systemImage: "note.text").font(.headline)
                Spacer()
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) { composing.toggle() }
                } label: {
                    Image(systemName: composing ? "chevron.up" : "square.and.pencil")
                        .frame(width: 22, height: 22).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(hasDraft && !composing ? Color.accentColor : Color.secondary)
                .help(composing ? "Hide the note box" : hasDraft ? "Show the note box (it has an unsaved note)" : "Write a note")
                .accessibilityLabel(composing ? "Hide the note box" : "Write a note")
            }
            if composing { composer }
            notesList
        }
        .padding(14)
        .frame(width: panelWidth, alignment: .leading)
        .background(scheme == .dark ? Color(white: 0.10) : Color(white: 0.97), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.primary.opacity(0.12)))
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var composer: some View {
        TextEditor(text: Binding(get: { store.drafts[scope] ?? "" }, set: { store.setDraft($0, for: scope) }))
            .font(.body).scrollContentBackground(.hidden)
            .padding(6).frame(height: 90)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
            .accessibilityLabel("Write a note")
        HStack {
            Text("Notes are saved on this Mac.").font(.caption2).foregroundStyle(.secondary)
            Spacer()
            Button("Add Note") { store.add(for: scope) }
                .disabled(!hasDraft)
        }
    }

    @ViewBuilder private var notesList: some View {
        if entries.isEmpty { Text("No notes yet").font(.caption).foregroundStyle(.secondary) }
        else {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(entries) { note in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(note.text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                            HStack {
                                Text(note.createdAt, format: .dateTime.month(.abbreviated).day()).font(.caption2).foregroundStyle(.secondary)
                                Spacer()
                                Button { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(note.text, forType: .string) } label: { Image(systemName: "doc.on.doc") }.help("Copy note")
                                Button { store.remove(note.id, for: scope) } label: { Image(systemName: "trash") }.help("Delete note")
                            }.buttonStyle(.borderless)
                        }.padding(10).background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 7))
                    }
                }
            }.frame(maxHeight: 300)
        }
    }
}

/// A saved prompt the ⚡️ list sends to a chat in one click.
struct QuickPrompt: Codable, Identifiable, Equatable {
    var id = UUID()
    var title: String
    var prompt: String
}

/// The prompt presets, kept in this Mac's preferences; /dev-sync to start with.
@MainActor
@Observable
final class QuickPrompts {
    static let shared = QuickPrompts()
    private let key = "macQuickPrompts"
    var prompts: [QuickPrompt] { didSet { save() } }
    private init() {
        if let data = AppPreferences.defaults.data(forKey: key), let saved = try? JSONDecoder().decode([QuickPrompt].self, from: data) {
            prompts = saved
        } else {
            prompts = [QuickPrompt(title: "Sync branches to main", prompt: "/dev-sync")]
        }
    }
    private func save() {
        if let data = try? JSONEncoder().encode(prompts) { AppPreferences.defaults.set(data, forKey: key) }
    }
}

/// The prompt presets: pick one to send it to this chat, exactly as if typed; edit the list in
/// place. From the thread sidebar's Task & work (disabled while a reply runs).
struct QuickPromptList: View {
    let send: (QuickPrompt) -> Void
    @State private var store = QuickPrompts.shared
    @State var editing = false
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Prompt presets").font(.headline)
                Spacer()
                Button(editing ? "Done" : "Edit") { editing.toggle(); if !editing { store.prompts.removeAll { $0.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } } }
            }
            if store.prompts.isEmpty && !editing {
                Text("No presets yet. Click Edit to add one.").font(.callout).foregroundStyle(.secondary)
            }
            ForEach($store.prompts) { $prompt in
                if editing {
                    HStack(alignment: .top, spacing: 8) {
                        VStack(spacing: 4) {
                            TextField("Name", text: $prompt.title).textFieldStyle(.roundedBorder)
                            TextField("Prompt, e.g. /dev-sync", text: $prompt.prompt, axis: .vertical)
                                .textFieldStyle(.roundedBorder).lineLimit(1...4)
                        }
                        Button { store.prompts.removeAll { $0.id == prompt.id } } label: { Image(systemName: "trash") }
                            .buttonStyle(.borderless).help("Delete preset")
                    }
                } else {
                    Button { send(prompt) } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(prompt.title.isEmpty ? prompt.prompt : prompt.title).font(.body.weight(.medium))
                            if !prompt.title.isEmpty {
                                Text(prompt.prompt).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 10).padding(.vertical, 7)
                        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Send \u{201C}\(prompt.prompt)\u{201D} to this session")
                }
            }
            if editing {
                Button("Add Preset", systemImage: "plus") { store.prompts.append(QuickPrompt(title: "", prompt: "")) }
            }
        }
        .padding(16)
        .frame(width: 320)
    }
}

/// The activity menu's icon: a twelve-pointed star with an exclamation point, drawn as a
/// line icon like the toolbar's SF Symbols (there's no twelve-point star among them).
struct AttentionStar: View {
    var body: some View {
        ZStack {
            StarShape(points: 12, innerRatio: 0.8)
                .stroke(.primary, style: StrokeStyle(lineWidth: 1.4, lineJoin: .round))
            Text("!").font(.system(size: 10, weight: .bold, design: .rounded)).offset(y: -0.5)
        }
        .accessibilityHidden(true)
    }
}

struct StarShape: Shape {
    var points: Int
    /// The inner corners' distance from the center, as a share of the outer ones'.
    var innerRatio: CGFloat
    func path(in rect: CGRect) -> Path {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let outer = min(rect.width, rect.height) / 2, inner = outer * innerRatio
        var path = Path()
        for i in 0..<(points * 2) {
            let angle = CGFloat(i) * .pi / CGFloat(points) - .pi / 2
            let radius = i.isMultiple(of: 2) ? outer : inner
            let point = CGPoint(x: center.x + cos(angle) * radius, y: center.y + sin(angle) * radius)
            if i == 0 { path.move(to: point) } else { path.addLine(to: point) }
        }
        path.closeSubpath()
        return path
    }
}


/// Unseen replies and currently running sessions share one compact sidebar footer.
struct SidebarActivityStrip: View {
    var showsEmptyState = false
    var hideDockedChatterbox = false
    @Environment(AppModel.self) private var model
    @AppStorage("sidebarActivityExpanded") private var expanded = true
    @AppStorage("sidebarActivityStripCards") private var cards = false
    private let appearance = ReaderStyleSettings()

    private var finished: [ChatSession] {
        let docked = hideDockedChatterbox ? model.chatterboxFamilyIDs : []
        return Attention.shared.activityFinished(in: model).filter { !docked.contains($0.id) }
    }
    private var working: [ChatSession] {
        let docked = hideDockedChatterbox ? model.chatterboxFamilyIDs : []
        var seen = Set<UUID>()
        let list = (model.activeSessions.filter { $0.isWaitingOnYou && ($0.record.workOf == nil || model.isAgentWork($0)) }
                    + Attention.shared.activityWorking(in: model))
            .filter { !docked.contains($0.id) && seen.insert($0.id).inserted }
        return list.sorted { a, b in
            if a.isWaitingOnYou != b.isWaitingOnYou { return a.isWaitingOnYou }
            return a.record.updatedAt == b.record.updatedAt
                ? a.id.uuidString < b.id.uuidString
                : a.record.updatedAt > b.record.updatedAt
        }
    }

    var body: some View {
        let docked = hideDockedChatterbox ? model.chatterboxFamilyIDs : []
        let replies = finished
        let running = working
        let needsYou = Attention.shared.workNeedingYou(in: model).filter { !docked.contains($0.id) }
        let replyEntries = families(replies)
        let runningEntries = families(running)
        let workingCount = running.count + needsYou.count
        let count = replies.count + workingCount
        if showsEmptyState || count > 0 {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Button { withAnimation(.smooth(duration: 0.2)) { expanded.toggle() } } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "chevron.right").font(.caption2)
                                .rotationEffect(.degrees(expanded ? 90 : 0))
                            Text("Activity").font(.caption.weight(.semibold))
                            Spacer()
                            if workingCount > 0 { Text("\(workingCount) working") }
                            if !replies.isEmpty {
                                Text("\(replies.count) new").foregroundStyle(.blue)
                            }
                        }.font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Activity, \(workingCount) working, \(replies.count) new replies")
                    if expanded, count > 0 {
                        ListCardsToggle(cards: $cards, compact: true)
                            .help("Show Activity as list or cards")
                    }
                    Button { model.showActivity() } label: {
                        Image(systemName: "arrow.up.right.square")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .frame(width: 18, height: 18)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Open Activity tab (⌘1)")
                    .accessibilityLabel("Open Activity tab")
                }
                if expanded {
                    if count == 0 {
                        Text("All caught up").font(.caption).foregroundStyle(.secondary)
                            .padding(.leading, 18).padding(.vertical, 4)
                    } else {
                        let hasWorkingSection = !needsYou.isEmpty || !runningEntries.isEmpty
                        let sectionCount = (replies.isEmpty ? 0 : 1) + (hasWorkingSection ? 1 : 0)
                        let itemCount = needsYou.count + replyEntries.count + runningEntries.count
                        let listHeight = min(160, CGFloat(itemCount) * 24 + CGFloat(sectionCount) * 20)
                        let cardsHeight = min(240, CGFloat(itemCount) * 66 + CGFloat(sectionCount) * 22)
                        ScrollView {
                            VStack(alignment: .leading, spacing: cards ? 6 : 0) {
                                if hasWorkingSection {
                                    heading("Working")
                                    if cards {
                                        VStack(alignment: .leading, spacing: 6) {
                                            ForEach(needsYou) { work in
                                                activityCard(work, running: true) { model.selectedID = work.id }
                                            }
                                            ForEach(runningEntries) { item in
                                                activityCard(item.session, running: true) {
                                                    if item.listed { open(item.session, running: true) } else { model.selectedID = item.session.id }
                                                }
                                            }
                                        }
                                    } else {
                                        ForEach(needsYou) { needsYouRow($0) }
                                        ForEach(runningEntries) { entry($0, running: true) }
                                    }
                                }
                                if !replies.isEmpty {
                                    heading("New replies")
                                    if cards {
                                        VStack(alignment: .leading, spacing: 6) {
                                            ForEach(replyEntries) { item in
                                                activityCard(item.session, running: false) {
                                                    if item.listed { open(item.session, running: false) } else { model.selectedID = item.session.id }
                                                }
                                            }
                                        }
                                    } else {
                                        ForEach(replyEntries) { entry($0, running: false) }
                                    }
                                }
                            }
                        }.frame(height: cards ? cardsHeight : listHeight)
                    }
                }
                // Below: the strip sits at the top, above the sessions.
                Divider().padding(.top, 4)
            }
        }
    }

    private func activityCard(_ session: ChatSession, running: Bool, action: @escaping () -> Void) -> some View {
        ThreadCard(
            session: session,
            expanded: false,
            iconOnly: false,
            selected: model.selectedID == session.id,
            showsThumbnail: false,
            showOrigin: true,
            open: action
        )
    }

    private func heading(_ title: String) -> some View {
        Text(title).font(.caption2.weight(.medium)).foregroundStyle(.secondary)
            .padding(.top, 4).padding(.bottom, 2)
    }

    private func activityHelp(_ session: ChatSession, running: Bool) -> String {
        let source = session.record.sidequestOf.flatMap { id in model.sessions.first { $0.id == id } }
        let title = source.map { "\($0.record.projectFolder != nil ? $0.projectName : $0.title) · \(session.title)" } ?? session.title
        let state = session.isWaitingOnYou ? "Needs you" : running ? session.record.provider.label + " is working" : "New reply"
        return "\(title) · \(state)"
    }

    /// A work thread waiting on you, as its front thread's row: "Chatterbox · Phone tabs".
    /// It opens the work thread, where the approval or question is.
    private func needsYouRow(_ work: ChatSession) -> some View {
        let front = work.record.workOf.flatMap { id in model.sessions.first { $0.id == id } }
        let name = front.map { $0.record.projectFolder != nil ? $0.projectName : $0.title } ?? work.title
        return Button { model.selectedID = work.id } label: {
            HStack(spacing: 7) {
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.attention)
                    .frame(width: 11, height: 11)
                Text(name).font(.caption).lineLimit(1).layoutPriority(1)
                Text("needs you in \(work.title)").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }.padding(.vertical, 4).padding(.horizontal, 2).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Open \(name): needs you in \(work.title)")
        .help("\(name) · \(work.title) needs you")
    }

    /// A row in Activity: a session, with its sidequests' news as icons after its name. When
    /// only a sidequest has news, the session's name is shown plainly (`listed` false).
    private struct ActivityEntry: Identifiable {
        let session: ChatSession
        let listed: Bool
        let quests: [ChatSession]
        var id: UUID { session.id }
    }

    /// One row per session; its sidequests ride along as icons on that row. Otherwise in the
    /// list's own order.
    private func families(_ list: [ChatSession]) -> [ActivityEntry] {
        let listed = Set(list.map(\.id))
        func parent(of session: ChatSession) -> ChatSession? {
            session.record.sidequestOf.flatMap { id in model.sessions.first { $0.id == id } }
        }
        var children: [UUID: [ChatSession]] = [:]
        for session in list {
            if let p = parent(of: session) { children[p.id, default: []].append(session) }
        }
        var entries: [ActivityEntry] = []
        var seen = Set<UUID>()
        for session in list {
            let head = parent(of: session) ?? session
            guard seen.insert(head.id).inserted else { continue }
            entries.append(ActivityEntry(session: head, listed: listed.contains(head.id),
                                         quests: children[head.id] ?? []))
        }
        return entries
    }

    private func open(_ session: ChatSession, running: Bool) {
        if running { Attention.shared.openWorkingChat(session.id, in: model) }
        else { Attention.shared.openFinishedChat(session.id, in: model) }
    }

    private func questTitle(_ session: ChatSession) -> String {
        session.title.hasPrefix("Sidequest · ") ? String(session.title.dropFirst("Sidequest · ".count)) : session.title
    }

    private func entry(_ entry: ActivityEntry, running: Bool) -> some View {
        let session = entry.session
        let name = session.record.projectFolder != nil ? session.projectName : session.title
        return HStack(spacing: 5) {
            Button {
                if entry.listed { open(session, running: running) } else { model.selectedID = session.id }
            } label: {
                HStack(spacing: 7) {
                    // A child waiting or working counts for the family; waiting-on-you replaces
                    // the working spinner with a yellow (!).
                    let childWaiting = entry.quests.contains { $0.isWaitingOnYou }
                    let childWorking = entry.quests.contains { $0.isRunning }
                    let waiting = (entry.listed && session.isWaitingOnYou) || childWaiting
                    if !entry.listed && !childWorking && !childWaiting {
                        Color.clear.frame(width: 11, height: 11)
                    } else if waiting {
                        Image(systemName: "exclamationmark.circle.fill")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Color.attention)
                            .frame(width: 11, height: 11)
                    } else if running || childWorking {
                        ActivitySpinner(color: appearance.style.color(for: session))
                            .frame(width: 11, height: 11)
                    } else {
                        // The reply's model color, as its spinner was while it worked.
                        Circle().fill(appearance.style.color(for: session)).frame(width: 6, height: 6).frame(width: 11, height: 11)
                    }
                    Text(name).font(.caption).lineLimit(1)
                        .foregroundStyle(entry.listed || childWorking || childWaiting ? .primary : .secondary)
                }.padding(.vertical, 4).padding(.horizontal, 2).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(entry.listed ? "Open \(session.isWaitingOnYou ? "session needing you" : running ? "working session" : "new reply") \(session.title)" : "Open \(session.title)")
            .help(entry.listed ? activityHelp(session, running: running) : "Open \(session.title)")
            // Its sidequests with news: an icon each, in the sidequest's model color. Hovering
            // shows the sidequest's title; clicking opens it.
            ForEach(entry.quests) { quest in
                Button { open(quest, running: running) } label: {
                    Image(systemName: "point.topleft.down.to.point.bottomright.curvepath")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(appearance.style.color(for: quest))
                        .opacity(running && !quest.isWaitingOnYou ? 0.75 : 1)
                        .frame(width: 18, height: 20)
                        // Waiting on you: yellow (!); working: small spinner on top right.
                        .overlay(alignment: .topTrailing) {
                            if quest.isWaitingOnYou {
                                Image(systemName: "exclamationmark.circle.fill")
                                    .font(.system(size: 8, weight: .semibold))
                                    .foregroundStyle(Color.attention)
                                    .offset(x: 3, y: -2)
                            } else if quest.isRunning {
                                ActivitySpinner(color: appearance.style.color(for: quest))
                                    .frame(width: 7, height: 7).offset(x: 3, y: -1)
                            }
                        }
                        .padding(.trailing, (quest.isWaitingOnYou || quest.isRunning) ? 3 : 0)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Open sidequest \(questTitle(quest))\(quest.isWaitingOnYou ? ", needs you" : quest.isRunning ? ", working" : "")")
                .help("\(questTitle(quest)) · \(quest.isWaitingOnYou ? "Needs you" : quest.isRunning ? quest.record.provider.label + " is working" : "New reply")")
            }
            Spacer(minLength: 0)
        }
        // The rest of the row opens the session too.
        .contentShape(Rectangle())
        .onTapGesture { if entry.listed { open(session, running: running) } else { model.selectedID = session.id } }
    }
}

/// At the top of the sidebar: replies that finished while you were elsewhere, newest first,
/// until you open them. The same list as the bell's; hidden when you're caught up.
struct UnseenRepliesStrip: View {
    var showsEmptyState = false
    @Environment(AppModel.self) private var model
    @AppStorage("sidebarUnseenRepliesExpanded") private var expanded = true
    private let appearance = ReaderStyleSettings()
    private var chats: [ChatSession] { Attention.shared.activityFinished(in: model) }
    var body: some View {
        if showsEmptyState || !chats.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Button { withAnimation(.smooth(duration: 0.2)) { expanded.toggle() } } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "chevron.right").font(.caption2.weight(.semibold))
                            .rotationEffect(.degrees(expanded ? 90 : 0))
                        Text("New replies").font(.subheadline.weight(.semibold))
                        Text("\(chats.count)").font(.caption.weight(.semibold).monospacedDigit())
                            .padding(.horizontal, 6).padding(.vertical, 1)
                            .background(Capsule().fill(Color.blue.opacity(0.85))).foregroundStyle(.white)
                        Spacer()
                    }.contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("New replies, \(chats.count)")
                if expanded {
                    VStack(spacing: 2) {
                        if chats.isEmpty {
                            Text("No new replies").font(.caption).foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading).padding(.leading, 18)
                        }
                        ForEach(chats.prefix(6)) { row($0) }
                        if chats.count > 6 {
                            Text("\(chats.count - 6) more in Activity").font(.caption).foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading).padding(.leading, 26)
                        }
                    }
                }
            }
        }
    }
    private func row(_ session: ChatSession) -> some View {
        Button { Attention.shared.openFinishedChat(session.id, in: model) } label: {
            HStack(spacing: 8) {
                Circle().fill(appearance.style.color(for: session)).frame(width: 6, height: 6)
                Image(session.record.provider.iconName).resizable().scaledToFit()
                    .frame(width: 12, height: 12)
                    .foregroundStyle(appearance.style.color(for: session))
                Text(session.record.projectFolder != nil ? session.projectName : session.title)
                    .lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                Text(ShortAge.string(since: session.record.updatedAt))
                    .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
            }
            .padding(.vertical, 4).padding(.horizontal, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(session.listSummary?.reply ?? session.items.last(where: { $0.kind == .assistant && $0.phase == .final })?.text.prefix(200).description ?? "Reply finished")
    }
}
