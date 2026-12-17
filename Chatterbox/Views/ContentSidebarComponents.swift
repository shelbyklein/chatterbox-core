import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct StudioCreationAlerts: ViewModifier {
    @Binding var naming: Bool
    @Binding var name: String
    @Binding var source: ChatSession?
    var destination: UUID?

    func body(content: Content) -> some View {
        content.sheet(isPresented: $naming, onDismiss: { source = nil }) {
            StudioDestinationSheet(source: source, initialName: name, destination: destination)
        }
    }
}

#if DEBUG
@MainActor enum StudioDestinationDebug {
    static var rootOrigin = CGPoint.zero
    static var folderFrame = CGRect.zero
    static var moveFrame = CGRect.zero
}
#endif

struct StudioDestinationSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let source: ChatSession?
    @State private var name: String
    @State private var destination: UUID?
    @State private var keepFolder = true
    @State private var error: String?

    init(source: ChatSession?, initialName: String, destination: UUID? = nil) {
        self.source = source
        _name = State(initialValue: initialName)
        _destination = State(initialValue: destination)
    }

    private var studio: Studio? { destination.flatMap { model.studio($0) } }
    private var isProject: Bool { source?.record.projectFolder != nil || source?.record.convertedProjectFolder != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(source == nil ? "New Studio" : "Move to Studio").font(.title2.bold())
            if source != nil {
                Picker("Destination", selection: $destination) {
                    Text("New Studio").tag(nil as UUID?)
                    ForEach(model.activeStudios) { studio in
                        Text(studio.name).tag(Optional(studio.id))
                    }
                }
                .accessibilityIdentifier("studioDestination")
            }
            if destination == nil {
                TextField("Studio name", text: $name).textFieldStyle(.roundedBorder)
            }
            if let source, let studio {
                Picker("Working folder", selection: $keepFolder) {
                    Text("Keep current folder").tag(true)
                    Text("Use Studio folder").tag(false)
                }.pickerStyle(.segmented)
                .accessibilityIdentifier("studioFolderChoice")
                #if DEBUG
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { StudioDestinationDebug.folderFrame = $0 }
                #endif
                Text(keepFolder ? source.workingFolder : studio.folder)
                    .font(.callout.monospaced()).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                Text(keepFolder ? "The thread joins this Studio and continues working in its current folder." : "The thread will work in the Studio’s shared folder. Changing folders resets Claude’s session; your visible history stays.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else if let source, isProject {
                let folder = source.workingFolder
                Text("The new Studio uses your existing folder: \(folder)")
                    .fixedSize(horizontal: false, vertical: true)
            }
            if source != nil {
                Text("History and drafts stay. No files move. Worktrees and Sidechats keep their own working folders.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if let error { Text(error).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(destination == nil ? (isProject ? "Convert" : "Create") : "Move") { submit() }
                    .keyboardShortcut(.defaultAction).accessibilityIdentifier("studioMove")
                    #if DEBUG
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { StudioDestinationDebug.moveFrame = $0 }
                    #endif
            }
        }
        .padding(24).frame(width: 480)
        .background(Color(nsColor: .windowBackgroundColor))
        #if DEBUG
        .onGeometryChange(for: CGPoint.self) { $0.frame(in: .global).origin } action: { StudioDestinationDebug.rootOrigin = $0 }
        #endif
    }

    private func submit() {
        guard destination == nil || studio != nil else { error = "This Studio is no longer available. Choose another destination."; return }
        let result: Studio?
        if let studio, let source {
            if isProject {
                result = model.convertProjectToStudio(source, into: studio, keepFolder: keepFolder)
            } else {
                result = model.joinStudio(source, studio: studio, keepFolder: keepFolder) ? studio : nil
            }
        } else if let source, isProject {
            result = model.convertProjectToStudio(source, named: name)
        } else {
            result = model.newStudio(named: name, moving: source)
        }
        if result != nil { dismiss() }
        else { error = "Couldn’t move this thread. Finish its reply or restart and check that both folders still exist." }
    }
}

struct NewSidechatControl: View {
    @Environment(AppModel.self) private var model
    let parent: ChatSession
    var iconOnly = false

    var body: some View {
        Group {
            if iconOnly {
                Button { model.askNewSidechat(of: parent) } label: {
                    Image(systemName: "bubble.left.and.bubble.right")
                }
                .buttonStyle(.plain).modifier(SideIcon.Tile())
            } else {
                Button("New Sidechat\u{2026}", systemImage: "bubble.left.and.bubble.right") { model.askNewSidechat(of: parent) }
            }
        }
        .accessibilityLabel("New Sidechat")
        .help("New Sidechat: a separate thread with a context handoff from this session, in the same folder")
    }
}

/// Lets a chat row be dragged onto a Studio; `nil` (a project chat) isn't draggable.
struct ChatDrag: ViewModifier {
    let id: UUID?

    func body(content: Content) -> some View {
        if let id { content.draggable(id.uuidString) } else { content }
    }
}

/// A Studio's heading in the sidebar. While it's collapsed it shows whether a chat inside
/// is working or waiting on you.
struct StudioRow: View {
    let studio: Studio
    let chats: [ChatSession]
    let collapsed: Bool
    var isDropTarget = false
    var pins: [Pin] = []
    var onOpenPin: () -> Void = {}
    var onNewChat: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            heading
            if !pins.isEmpty { PinPills(pins: pins, onOpen: onOpenPin).padding(.leading, 20) }
        }
        .padding(.vertical, 2)
        .background(RoundedRectangle(cornerRadius: 6)
            .fill(Color.highlight.opacity(isDropTarget ? 0.12 : 0))
            .padding(.horizontal, -6))
    }

    private var heading: some View {
        HStack(spacing: 6) {
            Image(systemName: "paintpalette")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(studio.name).lineLimit(1)
            Spacer(minLength: 0)
            if collapsed {
                if chats.contains(where: \.isWaitingOnYou) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color.attention)
                        .help("A session here is waiting on you")
                } else if chats.contains(where: { $0.isRunning || $0.hasBackgroundWork }) {
                    ActivitySpinner(color: .secondary).frame(width: 10, height: 10).help("A session here is working")
                } else if !chats.isEmpty {
                    Text("\(chats.count)").font(.caption.monospacedDigit()).foregroundStyle(.tertiary)
                }
            }
            Button(action: onNewChat) { Image(systemName: "square.and.pencil") }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help("New session in \(studio.name)")
                .accessibilityLabel("New Session in \(studio.name)")
        }
    }
}

/// Pinned threads can come from any sidebar page; identify their source quietly.
struct SessionOriginLabel: View {
    let session: ChatSession
    @Environment(AppModel.self) private var model

    /// Hub-only origin text (`Hub › Space`, or `Hub` at hub root); nil for non-Hub threads.
    static func hubOnlyText(for session: ChatSession, in model: AppModel) -> String? {
        if let hubID = session.record.hubID, let hub = model.hub(hubID) {
            return hubOrigin(for: session, in: hub)
        }
        if let folder = session.record.projectFolder {
            let norm = RuntimePaths.normalize(folder)
            if let hub = model.activeHubs.first(where: { hub in
                hub.spokes.contains { $0.kind == .project && (norm == $0.normalizedTarget || norm.hasPrefix($0.normalizedTarget + "/")) }
            }) {
                return hubOrigin(for: session, in: hub)
            }
        }
        return nil
    }

    static func text(for session: ChatSession, in model: AppModel) -> String {
        if let hubID = session.record.hubID, let hub = model.hub(hubID) {
            return hubOrigin(for: session, in: hub)
        }
        if let folder = session.record.projectFolder {
            let norm = RuntimePaths.normalize(folder)
            if let hub = model.activeHubs.first(where: { hub in
                hub.spokes.contains { $0.kind == .project && (norm == $0.normalizedTarget || norm.hasPrefix($0.normalizedTarget + "/")) }
            }) {
                return hubOrigin(for: session, in: hub)
            }
            return "Project"
        }
        if let studio = model.studio(for: session) { return "Studio · \(studio.name)" }
        if session.record.studioID != nil { return "Studio" }
        if let category = model.chatCategory(session.record.chatCategoryID) {
            return "Chat \u{203A} \(category.name)"
        }
        return "Chat"
    }

    private static func hubOrigin(for session: ChatSession, in hub: Hub) -> String {
        if let tf = session.record.threadFolder {
            let normTF = RuntimePaths.normalize(tf)
            if let spoke = hub.spokes.first(where: { $0.kind == .project && (normTF == $0.normalizedTarget || normTF.hasPrefix($0.normalizedTarget + "/")) }) {
                let key = SpaceIcons.key(studioID: nil, projectFolder: spoke.normalizedTarget)
                let spaceName = SpaceIcons.shared.name(forKey: key) ?? spoke.trimmedLabel ?? URL(fileURLWithPath: spoke.normalizedTarget).lastPathComponent
                return "\(hub.name) \u{203A} \(spaceName)"
            }
            if normTF != RuntimePaths.normalize(hub.folder) {
                return "\(hub.name) \u{203A} \(URL(fileURLWithPath: normTF).lastPathComponent)"
            }
        } else if let folder = session.record.projectFolder {
            let normFolder = RuntimePaths.normalize(folder)
            if let spoke = hub.spokes.first(where: { $0.kind == .project && (normFolder == $0.normalizedTarget || normFolder.hasPrefix($0.normalizedTarget + "/")) }) {
                let key = SpaceIcons.key(studioID: nil, projectFolder: spoke.normalizedTarget)
                let spaceName = SpaceIcons.shared.name(forKey: key) ?? spoke.trimmedLabel ?? URL(fileURLWithPath: spoke.normalizedTarget).lastPathComponent
                return "\(hub.name) \u{203A} \(spaceName)"
            }
        }
        return hub.name
    }

    var body: some View {
        let text = Self.text(for: session, in: model)
        Text(text).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            .help(text)
    }
}

/// A change made here (tags, name, place, settings…) the background service hasn't confirmed
/// for a while: nothing shows for the first `RuntimeOutbox.slowAfter` seconds (RuntimeOutbox).
struct PendingSaveLabel: View {
    let session: ChatSession
    var compact = false
    var body: some View {
        if let status = RuntimeOutbox.shared.status(session.id) {
            switch status {
            case .saving:
                label("Saving\u{2026}", icon: "arrow.up.circle")
                    .help("A change to this session is on its way to Chatterbox's background service.")
            case .retrying(let problem):
                label("Not saved yet", icon: "arrow.clockwise.circle")
                    .help("A change to this session hasn't reached Chatterbox's background service yet; it keeps trying, and goes when it's back. (\(problem))")
            }
        }
    }
    private func label(_ text: String, icon: String) -> some View {
        Group {
            if compact { Image(systemName: icon).accessibilityLabel(text) } else { Label(text, systemImage: icon) }
        }
        .font(.caption2).foregroundStyle(.secondary)
    }
}

/// A pinned session in the sidebar, as compact as an Activity row: its status, then its title.
struct PinnedSidebarRow: View {
    @Environment(AppModel.self) private var model
    @Environment(\.readerStyle) private var readerStyle
    let session: ChatSession

    var body: some View {
        HStack(spacing: 7) {
            // Always takes its slot, so titles line up with or without a status.
            ZStack {
                Color.clear
                if session.isWaitingOnYou {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color.attention)
                        .help("Needs your attention")
                } else if session.isRunning {
                    ActivitySpinner(color: readerStyle.color(for: session))
                        .help("\(session.record.provider.label) is working")
                } else if session.hasBackgroundWork {
                    ActivitySpinner(color: .secondary).help("Running in the background")
                } else if Attention.shared.unread.contains(session.id) {
                    Circle().fill(Color.highlight).frame(width: 6, height: 6).help("New reply")
                }
            }.frame(width: 11, height: 11)
            Text(session.record.projectFolder != nil ? session.projectName : session.title)
                .font(.caption.weight(session.isWaitingOnYou ? .semibold : .regular)).lineLimit(1)
            Spacer(minLength: 6)
            PendingSaveLabel(session: session, compact: true)
            // Where it's from, on the same line: "USA Archery", "Project", "Chat". A long
            // title gives way to it.
            Text(origin).font(.caption2).foregroundStyle(.secondary).lineLimit(1).fixedSize()
        }
        .padding(.vertical, 4).padding(.horizontal, 2)
        .help(pinnedHelp)
        .accessibilityElement(children: .combine)
    }

    /// A Studio session names its Studio; others say Project or Chat.
    private var origin: String {
        model.studio(for: session)?.name ?? SessionOriginLabel.text(for: session, in: model)
    }

    /// Where it lives ("Studio · USA Archery").
    private var pinnedHelp: String {
        let title = session.record.projectFolder != nil ? session.projectName : session.title
        return "\(title) · \(SessionOriginLabel.text(for: session, in: model))"
    }
}

/// Rows and cards in the sidebar's Pinned section (which names each one's place) rather than
/// in their own list (which marks them with a pin, first).
struct InPinnedSectionKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    var inPinnedSection: Bool {
        get { self[InPinnedSectionKey.self] }
        set { self[InPinnedSectionKey.self] = newValue }
    }
}

/// The pin beside a pinned session's name in its own list.
struct PinnedMark: View {
    var body: some View {
        Image(systemName: "pin.fill").font(.system(size: 9, weight: .semibold)).foregroundStyle(.orange)
            .rotationEffect(.degrees(45)).accessibilityLabel("Pinned")
    }
}

struct SidebarRow: View {
    @Environment(\.inPinnedSection) private var inPinnedSection
    @Environment(\.inStudioList) private var inStudioList
    @Environment(\.readerStyle) private var readerStyle
    @Environment(AppModel.self) private var model
    /// Centers a shape (spinner, dot) on the first line of text, which it's baseline-aligned
    /// with; shapes have no baseline, so they'd otherwise sit on it and look low.
    static func centerOnTextLine(_ d: ViewDimensions) -> CGFloat { d.height / 2 + 4 }

    let session: ChatSession
    /// Shown while ⌘ is held.
    var shortcut: Int?
    /// A project's own pins, shown as pills under its name.
    var pins: [Pin] = []
    /// Called before a pill opens, so the page opens with this chat beside it.
    var onOpenPin: () -> Void = {}
    /// Inside a family card under its parent: a smaller name.
    var compact = false
    /// Show where the thread lives (e.g. Hub › Space or Chat) underneath its title.
    var showOrigin = false
    /// The parent's tags, not repeated on a child's row.
    var parentTags: [String] = []
    private var tags: [String] {
        session.tags.filter { tag in !parentTags.contains { $0.caseInsensitiveCompare(tag) == .orderedSame } }
    }
    /// Settings → Appearance → Sidebar: room between a row's lines.
    @AppStorage("sidebarLineSpacing") private var lineSpacing = 2.0
    @AppStorage(ProjectSort.key) private var projectSort = ProjectSort.recent.rawValue
    @State private var loadedProjectIcon: NSImage?
    @State private var loadedThumbnail: NSImage?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            if Flavor.studioConfigured && !compact { ComputerIcon(Flavor.localComputer) }
            if let agent = DeskModel.shared.agent(for: session) {
                DeskAgentAvatar(agent: agent, size: 17)
                    .alignmentGuide(.firstTextBaseline) { $0.height / 2 + 4 }
            } else if let folder = session.record.projectFolder, let icon = ProjectIcons.shared.icons[folder] ?? loadedProjectIcon {
                Image(nsImage: icon).resizable().scaledToFit().frame(width: 15, height: 15)
                    .clipShape(RoundedRectangle(cornerRadius: 3.5, style: .continuous))
                    .alignmentGuide(.firstTextBaseline) { $0.height / 2 + 4 }
                    .accessibilityLabel(session.projectName)
            }
            // A Studio chat shows its latest image, as its card on the Studios page does.
            if session.record.studioID != nil, let thumbnail = ThreadThumbnails.shared.images[session.id] ?? loadedThumbnail {
                Image(nsImage: thumbnail).resizable().scaledToFill().frame(width: 30, height: 30)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Color.primary.opacity(0.12)))
                    .alignmentGuide(.firstTextBaseline) { $0.height / 2 + 4 }
                    .accessibilityHidden(true)
            }
            if session.record.bedrockModel != nil {
                Image(systemName: "cloud.fill")
                    .resizable().scaledToFit().frame(width: 11, height: 11)
                    .accessibilityLabel("Bedrock")
                    .foregroundStyle(readerStyle.color(for: session))
                    .help("Amazon Bedrock")
            } else {
                Image(session.record.provider.iconName)
                    .resizable().scaledToFit().frame(width: 11, height: 11)
                    .accessibilityLabel(session.record.provider.label)
                    .foregroundStyle(readerStyle.color(for: session))
                    .help(session.record.provider == session.record.backend ? session.record.provider.label : "Claude model via Codex")
            }
            if session.record.projectFolder != nil {
                VStack(alignment: .leading, spacing: lineSpacing) {
                    HStack(spacing: 4) {
                        if model.isPinnedThread(session), !inPinnedSection { PinnedMark() }
                        Text(session.projectName).font(compact ? .callout : nil).lineLimit(1)
                    }
                    if inStudioList { StudioProjectBadge() }
                    if showOrigin || (model.isPinnedThread(session) && inPinnedSection) { SessionOriginLabel(session: session) }
                    if !tags.isEmpty {
                        TagPills(tags: tags)
                    }
                    if !pins.isEmpty {
                        PinPills(pins: pins, onOpen: onOpenPin)
                    }
                    // How far this checkout's branch has drifted from main (worktrees especially).
                    if let status = GitStatusStore.shared.status(for: session.record.projectFolder), let drift = status.mainDriftText {
                        Label(drift + (status.divergedAt.map { " \u{00B7} " + ShortAge.string(since: $0) } ?? ""), systemImage: "arrow.triangle.branch")
                            .font(.caption2)
                            .foregroundStyle((status.behindMain ?? 0) > 20 ? Color.orange : Color.secondary)
                            .help("\(status.branch ?? "This branch") against \(status.mainRef ?? "main"): \(status.aheadOfMain ?? 0) commits not on it, \(status.behindMain ?? 0) on it not here")
                    }
                    // Sorted by Most Active: today's turns, the number the order is based on.
                    if projectSort == ProjectSort.active.rawValue {
                        let today = session.activityRank.day
                        Label("\(today)", systemImage: "flame")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(today == 0 ? Color.secondary : Color.orange)
                            .help(today == 0 ? "No turns in the last 24 hours" : "\(today) turn\(today == 1 ? "" : "s") in the last 24 hours")
                    }
                    // What happened last, rather than the chat's title.
                    if let summary = session.lastActionSummary ?? (session.title != "New chat" ? session.title : nil) {
                        Text(summary).font(.caption.weight(session.isWaitingOnYou ? .semibold : .regular))
                            .foregroundStyle(session.isWaitingOnYou ? Color.attention : Color.metadata).lineLimit(1)
                            .help(session.title)
                    }
                }
                .help(session.record.projectFolder ?? "")
                .task(id: "\(session.record.projectFolder ?? "")|\(ProjectIcons.shared.editRevision)") {
                    loadedProjectIcon = await ProjectIcons.shared.loadIcon(session.record.projectFolder)
                }
            } else {
                VStack(alignment: .leading, spacing: lineSpacing) {
                    HStack(spacing: 4) {
                        if model.isPinnedThread(session), !inPinnedSection { PinnedMark() }
                        Text(session.title).font(compact ? .callout : nil).lineLimit(1)
                    }
                    if showOrigin || (model.isPinnedThread(session) && inPinnedSection) { SessionOriginLabel(session: session) }
                    if !tags.isEmpty { TagPills(tags: tags) }
                }
            }
            if session.record.automationID != nil {
                Label("Automation", systemImage: "clock.arrow.circlepath").font(.caption2).foregroundStyle(.secondary)
                    .help("This project's Automation thread: its scheduled runs report and ask here.")
            } else if session.record.workOf != nil && !model.isAgentWork(session) {
                Text("Work").font(.caption2).foregroundStyle(.secondary)
                    .help("A work thread: it reports back to its front thread when it's done.")
            }
            Spacer(minLength: 0)
            if !session.queuedItems.isEmpty {
                QueuedCountBadge(count: session.queuedItems.count, isRunning: session.isRunning, accent: readerStyle.queuedColor)
                    .alignmentGuide(.firstTextBaseline, computeValue: Self.centerOnTextLine)
            }
            SessionBrowserShortcut(session: session, compact: true)
                .alignmentGuide(.firstTextBaseline, computeValue: Self.centerOnTextLine)
            if !inStudioList {
                LinkedStudioShortcut(folder: session.record.projectFolder)
                    .alignmentGuide(.firstTextBaseline, computeValue: Self.centerOnTextLine)
            }
            PendingSaveLabel(session: session, compact: true)
            // A finished reply you haven't seen (waiting-on-you uses the yellow (!) badge instead).
            if Attention.shared.unread.contains(session.id) && !session.isWaitingOnYou {
                Circle().fill(Color.highlight).frame(width: 7, height: 7)
                    .alignmentGuide(.firstTextBaseline, computeValue: Self.centerOnTextLine)
                    .help("New reply")
            }
            if let shortcut {
                Text("\u{2318}\(shortcut)")
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(RoundedRectangle(cornerRadius: 4).fill(.quaternary))
                    .foregroundStyle(.secondary)
            } else if session.isWaitingOnYou {
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.attention)
                    .alignmentGuide(.firstTextBaseline, computeValue: Self.centerOnTextLine)
                    .help("Needs your attention")
            } else if session.isRunning {
                if let started = session.record.turnStartedAt {
                    TimelineView(.periodic(from: .now, by: 15)) { context in
                        let minutes = Int(context.date.timeIntervalSince(started)) / 60
                        if minutes >= 1 {
                            Text("\(minutes)m").font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                        }
                    }
                }
                ActivitySpinner(color: readerStyle.color(for: session))
                    .frame(width: 10, height: 10)
                    .alignmentGuide(.firstTextBaseline, computeValue: Self.centerOnTextLine)
                    .help("\(session.record.provider.label) is working")
            } else if session.hasBackgroundWork {
                // The reply is done, but a subagent or command is still going.
                ActivitySpinner(color: .secondary)
                    .frame(width: 10, height: 10)
                    .alignmentGuide(.firstTextBaseline, computeValue: Self.centerOnTextLine)
                    .help("Running in the background: \(session.backgroundTasks.map(\.title).joined(separator: ", "))")
            } else if session.record.projectFolder != nil {
                // How long the project has been quiet; faded once it's gone stale.
                let stale = session.isStale
                Text(ShortAge.string(since: session.lastActivity))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(stale ? .tertiary : .secondary)
                    .help("Last active \(session.lastActivity.formatted(.relative(presentation: .named)))" + (stale ? " (stale)" : ""))
            }
        }
        .task(id: session.record.studioID == nil ? "" : ThreadThumbnails.key(session)) {
            if session.record.studioID != nil { loadedThumbnail = await ThreadThumbnails.shared.load(session) }
        }
    }
}

/// Compact queued prompt pill on Mac cards and sidebar rows, styled with the Queued Messages
/// color chosen in Appearance (stronger fill and outline once the turn finishes and prompts are ready).
struct QueuedCountBadge: View {
    let count: Int
    let isRunning: Bool
    let accent: Color
    var scale: CGFloat = 1
    var body: some View {
        HStack(spacing: 2.5 * scale) {
            Image(systemName: "clock")
                .font(.system(size: 8.5 * scale, weight: .bold))
            Text("\(count)")
                .font(.system(size: 10 * scale, weight: .bold).monospacedDigit())
        }
        .foregroundStyle(accent)
        .padding(.horizontal, 5.5 * scale)
        .padding(.vertical, 1.5 * scale)
        .background(accent.opacity(isRunning ? 0.16 : 0.26), in: Capsule())
        .overlay(Capsule().strokeBorder(accent.opacity(isRunning ? 0 : 0.55), lineWidth: 1))
        .fixedSize()
        .help(isRunning
              ? "\(count) queued prompt\(count == 1 ? "" : "s") waiting behind this turn"
              : "\(count) queued prompt\(count == 1 ? "" : "s") ready to send")
    }
}

/// A project's tags as small colored pills, wrapping onto more lines if needed. Hidden on cards
/// and rows when the sidebar's Show Tag Pills is off (`always`: shown anyway, as the quick switcher's).
struct TagPills: View {
    let tags: [String]
    var always = false
    @AppStorage("sidebarTagPills") private var shown = true

    var body: some View {
        if shown || always { pills }
    }

    private var pills: some View {
        FlowLayout(spacing: 4) {
            ForEach(tags, id: \.self) { tag in
                Text(tag)
                    .font(.system(size: 10, weight: .medium))
                    .lineLimit(1)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(Capsule().fill(Self.color(for: tag).opacity(0.22)))
                    .foregroundStyle(Self.color(for: tag))
            }
        }
    }

    /// The same tag always gets the same color.
    static func color(for tag: String) -> Color {
        let palette: [Color] = [.blue, .purple, .pink, .orange, .green, .teal, .indigo, .red, .mint, .brown]
        let hash = tag.lowercased().unicodeScalars.reduce(5381) { ($0 &* 33) &+ Int($1.value) }
        return palette[abs(hash) % palette.count]
    }
}

/// Lays children out left to right, wrapping to a new line when a row fills up.
struct FlowLayout: Layout {
    var spacing: CGFloat = 4

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, widest: CGFloat = 0
        for view in subviews {
            let raw = view.sizeThatFits(.unspecified)
            let w = maxWidth.isFinite ? min(raw.width, maxWidth) : raw.width
            let h = raw.height
            if x > 0, x + w > maxWidth + 0.5 { x = 0; y += rowHeight + spacing; rowHeight = 0 }
            x += w + spacing
            rowHeight = max(rowHeight, h)
            widest = max(widest, x - spacing)
        }
        let finalWidth = maxWidth.isFinite ? maxWidth : widest
        return CGSize(width: finalWidth, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, rowHeight: CGFloat = 0
        for view in subviews {
            let raw = view.sizeThatFits(.unspecified)
            let w = min(raw.width, bounds.width)
            let h = raw.height
            if x > bounds.minX, x + w > bounds.maxX + 0.5 { x = bounds.minX; y += rowHeight + spacing; rowHeight = 0 }
            view.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(width: w, height: h))
            x += w + spacing
            rowHeight = max(rowHeight, h)
        }
    }
}

/// The sidebar on a chosen background.
struct ThemedSidebar: ViewModifier {
    let background: String
    func body(content: Content) -> some View {
        let color = Theme.sidebar(background)
        content
            .scrollContentBackground(color == nil ? .automatic : .hidden)
            .background(color ?? .clear)
    }
}

/// The chat side, and the toolbar over it, on a chosen background.
struct ThemedDetail: ViewModifier {
    let background: String
    func body(content: Content) -> some View {
        let color = Theme.background(background)
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(color ?? .clear)
            .toolbarBackground(color ?? .clear, for: .windowToolbar)
            .toolbarBackground(color == nil ? .automatic : .visible, for: .windowToolbar)
    }
}

/// Light or dark, and the highlight. Colors are read as views draw, so a change redraws all.
struct ThemedWindow: ViewModifier {
    let scheme: String
    let background: String
    let highlight: String
    func body(content: Content) -> some View {
        content
            .id(background + "|" + highlight)
            .preferredColorScheme(Theme.colorScheme(background: background, scheme: scheme))
            .tint(highlight == "default" ? nil : Color.highlight)
    }
}


// MARK: - The sidebar's layout

/// The sidebar pages below Activity and the global pinned sessions.
#if DEBUG
/// Where each divider is drawn, for interaction tests.
@MainActor enum SidebarDebug {
    static var dividers: [String: CGRect] = [:]
    static var archive: CGRect = .zero
    static var chatterboxDock: CGRect = .zero
    static var search: CGRect = .zero
    static var viewToggle: CGRect = .zero
    static var activity: CGRect = .zero
    static var pinned: CGRect = .zero
    static var headers: [String: CGRect] = [:]
    static var pinnedRows: [UUID: CGRect] = [:]
    /// List view's family cards, their rows, and their Show more / Show less buttons.
    static var families: [UUID: CGRect] = [:]
    static var rows: [UUID: CGRect] = [:]
    static var familyToggles: [UUID: CGRect] = [:]
    static var rowActions: [UUID: CGRect] = [:]
    static var familyHide: [UUID: CGRect] = [:]
    static var familyCollapsed: [UUID: CGRect] = [:]
}
#endif

/// Which thread families show all their children (ThreadFamilyLimit) in the sidebar's list and
/// cards, for as long as the app runs.
@MainActor @Observable final class FamilyExpansion {
    static let shared = FamilyExpansion()
    var ids: Set<UUID> = []
    func toggle(_ id: UUID) { if ids.contains(id) { ids.remove(id) } else { ids.insert(id) } }
    /// Families folded down to their parent and a one-line count (Hide), kept across launches.
    var collapsed: Set<UUID> = Set((AppPreferences.defaults.stringArray(forKey: "sidebarCollapsedFamilies") ?? []).compactMap(UUID.init)) {
        didSet { AppPreferences.defaults.set(collapsed.map(\.uuidString), forKey: "sidebarCollapsedFamilies") }
    }
    func toggleCollapsed(_ id: UUID) { if collapsed.contains(id) { collapsed.remove(id) } else { collapsed.insert(id) } }
    func visible(_ children: [ChatSession], of parent: UUID) -> (shown: [ChatSession], hidden: Int) {
        ThreadFamilyLimit.visible(children, expanded: ids.contains(parent), updatedAt: \.lastActivity) { $0.isWaitingOnYou || $0.isRunning }
    }
}

/// On hover over a temporary session's row: Archive and Delete at its right edge.
struct TemporaryRowActions: ViewModifier {
    let enabled: Bool
    let id: UUID
    let archive: () -> Void
    let delete: () -> Void
    @State private var hovered = false

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .trailing) {
                if enabled && hovered {
                    HStack(spacing: 2) {
                        Button(action: archive) { Image(systemName: "archivebox") }
                            .help("Archive")
                            .accessibilityLabel("Archive")
                        Button(action: delete) { Image(systemName: "trash") }
                            .help("Delete\u{2026}")
                            .accessibilityLabel("Delete")
                    }
                    .buttonStyle(.borderless)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6).padding(.vertical, 3)
                    // Solid, so the row's label underneath doesn't show through.
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .controlBackgroundColor)))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.primary.opacity(0.1)))
                    .padding(.trailing, 6)
                    .transition(.opacity)
                    #if DEBUG
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { SidebarDebug.rowActions[id] = $0 }
                    #endif
                }
            }
            // After the overlay, so the row and its buttons are one hover area: moving onto a
            // button no longer counts as leaving the row (which hid the buttons, then showed
            // them again, over and over).
            .contentShape(Rectangle())
            .onHover { hovered = enabled && $0 }
            #if DEBUG
            .onAppear { if TemporaryRowActions.forceHover, enabled { hovered = true } }
            #endif
    }

    #if DEBUG
    /// Tests: show the actions without a pointer.
    static var forceHover = false
    #endif
}

/// A collapsed family's one line: "▸ 4 threads · 1 working"; a click opens it again.
struct FamilyCollapsedLine: View {
    let parent: UUID
    let children: [ChatSession]
    var scale: CGFloat = 1
    var leading: CGFloat = 46

    var body: some View {
        let working = children.filter(\.isRunning).count, waiting = children.filter(\.isWaitingOnYou).count
        let parts = ["\(children.count) thread\(children.count == 1 ? "" : "s")",
                     working > 0 ? "\(working) working" : nil, waiting > 0 ? "\(waiting) need\(waiting == 1 ? "s" : "") you" : nil].compactMap { $0 }
        Button { withAnimation(.smooth(duration: 0.2)) { FamilyExpansion.shared.toggleCollapsed(parent) } } label: {
            HStack(spacing: 5) {
                Image(systemName: "chevron.right").font(.system(size: 8 * scale, weight: .bold))
                if waiting > 0 { Circle().fill(Color.attention).frame(width: 5 * scale, height: 5 * scale) }
                Text(parts.joined(separator: " \u{00B7} ")).font(.system(size: 10.5 * scale, weight: .medium))
            }
            .foregroundStyle(.secondary)
            .padding(.leading, leading).padding(.vertical, 3)
            .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Show this session's sidechats and sidequests")
        .accessibilityLabel("Show \(parts.joined(separator: ", "))")
        #if DEBUG
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { SidebarDebug.familyCollapsed[parent] = $0 }
        #endif
    }
}

/// The grab area of a divider between sidebar sections: drag to resize (reports how far the
/// pointer has moved down since the press), double-click to reset.
struct DividerHandle: NSViewRepresentable {
    let onDrag: (CGFloat) -> Void
    let onEnd: () -> Void
    let onDoubleClick: () -> Void

    func makeNSView(context: Context) -> HandleView { HandleView() }
    func updateNSView(_ view: HandleView, context: Context) {
        view.onDrag = onDrag; view.onEnd = onEnd; view.onDoubleClick = onDoubleClick
    }

    final class HandleView: NSView {
        var onDrag: ((CGFloat) -> Void)?
        var onEnd: (() -> Void)?
        var onDoubleClick: (() -> Void)?
        private var startY: CGFloat?
        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func resetCursorRects() { addCursorRect(bounds, cursor: .resizeUpDown) }
        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2 { startY = nil; onDoubleClick?(); return }
            startY = screenY(event)
        }

        private func screenY(_ event: NSEvent) -> CGFloat {
            window.map { $0.convertPoint(toScreen: event.locationInWindow).y } ?? event.locationInWindow.y
        }
        override func mouseDragged(with event: NSEvent) {
            guard let startY else { return }
            // Screen coordinates rise upward; a drag down makes the upper section taller.
            onDrag?(startY - screenY(event))
        }
        override func mouseUp(with event: NSEvent) {
            guard startY != nil else { return }
            startY = nil
            onEnd?()
        }
    }
}

/// New Worktree (name it), Remove Worktree (confirm), and what git said if either failed.
struct WorktreeAlerts: ViewModifier {
    @Environment(AppModel.self) private var model
    @Binding var parent: ChatSession?
    @Binding var name: String
    @Binding var removing: ChatSession?
    @Binding var error: String?

    func body(content: Content) -> some View {
        content
            .alert("New Worktree", isPresented: Binding(get: { parent != nil }, set: { if !$0 { parent = nil } })) {
                TextField("Branch name", text: $name)
                Button("Create") {
                    guard let project = parent else { return }
                    let branch = name
                    Task { do { try await model.newWorktree(of: project, name: branch) } catch { self.error = error.localizedDescription } }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("A separate copy of \(parent?.projectName ?? "the project") on its own branch, next to it, with its own chat. Work there won't touch main until you merge it.")
            }
            .alert("Remove Worktree?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } })) {
                Button("Remove", role: .destructive) {
                    guard let chat = removing else { return }
                    Task { do { try await model.removeWorktree(chat) } catch { self.error = error.localizedDescription } }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Deletes the worktree folder and archives its chat. The branch \u{201C}\(removing?.record.worktreeBranch ?? "")\u{201D} stays, so committed work isn't lost. Git won't remove it if it has uncommitted changes.")
            }
            .alert("Worktree", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(error ?? "")
            }
    }
}

/// Selecting here links navigation only; it never converts or moves a project.
struct ProjectStudioLinkMenu: View {
    @Environment(AppModel.self) private var model
    let folder: String
    var body: some View {
        Menu("Linked Studio", systemImage: "paintpalette") {
            Button {
                ProjectStudioLinks.shared.set(nil, for: folder)
            } label: {
                if ProjectStudioLinks.shared.studioID(for: folder) == nil { Label("None", systemImage: "checkmark") }
                else { Text("None") }
            }
            Divider()
            ForEach(model.activeStudios) { studio in
                Button { ProjectStudioLinks.shared.set(studio.id, for: folder) } label: {
                    if ProjectStudioLinks.shared.studioID(for: folder) == studio.id { Label(studio.name, systemImage: "checkmark") }
                    else { Text(studio.name) }
                }
            }
            if model.activeStudios.isEmpty { Text("Create a Studio first").foregroundStyle(.secondary) }
        }
    }
}

/// A project shortcut to chats in its one linked Studio.
struct LinkedStudioShortcut: View {
    @Environment(AppModel.self) private var model
    let folder: String?
    var compact = false
    var body: some View {
        if let folder, let studio = model.linkedStudio(for: folder) {
            Menu {
                Text(studio.name)
                Divider()
                let chats = model.chats(in: studio).sorted { $0.lastActivity > $1.lastActivity }
                ForEach(chats) { chat in
                    Button(chat.title) { model.openLinkedStudioChat(chat.id, for: folder) }
                }
                if chats.isEmpty { Text("No open sessions in this Studio") }
            } label: {
                Image(systemName: "paintpalette").font(.system(size: compact ? 12 : 14))
                    .frame(width: compact ? 18 : 24, height: compact ? 18 : 24).contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden)
            .foregroundStyle(.secondary)
            .help("Open a session in \(studio.name)")
            .accessibilityLabel("Open linked Studio: \(studio.name)")
        }
    }
}

/// A session shortcut to its Agent Browser tabs (mirrors `LinkedStudioShortcut`).
struct SessionBrowserShortcut: View {
    @Environment(AppModel.self) private var model
    let session: ChatSession
    var compact = false
    private var client: AgentBrowserClient { AgentBrowserClient.shared }
    var body: some View {
        let count = client.tabCount(forSession: session.id)
        if count > 0 {
            Button {
                model.selectedID = session.id
                client.selectSessionTab(session.id)
                model.showingAgentBrowser = true
            } label: {
                Image(systemName: "globe")
                    .font(.system(size: compact ? 12 : 14))
                    .frame(width: compact ? 18 : 24, height: compact ? 18 : 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("\(count) browser tab\(count == 1 ? "" : "s") — click to open")
            .accessibilityLabel("Open \(count) browser tab\(count == 1 ? "" : "s") for \(session.title)")
            .accessibilityIdentifier("session-browser-shortcut")
        }
    }
}

/// Live drag-and-drop reorder delegate for Studio rows in `StudioRail` and `StudioOverview`.
struct StudioReorderDropDelegate: DropDelegate {
    let targetID: UUID?
    let model: AppModel
    @Binding var draggingID: UUID?

    func validateDrop(info: DropInfo) -> Bool { draggingID != nil }

    func dropEntered(info: DropInfo) {
        guard let dragged = draggingID, let targetID, dragged != targetID else { return }
        withAnimation(.smooth(duration: 0.18)) {
            model.moveStudio(dragged, to: targetID)
        }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: draggingID != nil ? .move : .cancel)
    }

    func performDrop(info: DropInfo) -> Bool {
        let handled = draggingID != nil
        draggingID = nil
        return handled
    }
}

/// The first level of a Studio's sidebar: every Studio, with a badge for what needs you.
/// Picking one opens its newest session. Drag rows to reorder.
struct StudioRail: View {
    @Environment(AppModel.self) private var model
    /// Opens ContentView's New Studio sheet.
    let newStudio: () -> Void
    /// Opens ContentView's rename prompt.
    let rename: (Studio) -> Void
    @State private var draggingID: UUID?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text("STUDIOS").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                    Spacer()
                    Button(action: newStudio) { Image(systemName: "plus") }
                        .buttonStyle(.borderless).help("New Studio").accessibilityLabel("New Studio")
                }
                .padding(.horizontal, 8).padding(.bottom, 4)
                ForEach(model.activeStudios) { studio in row(studio) }
            }
            .padding(.horizontal, 8).padding(.vertical, 12)
            .onHover { hovering in if hovering && draggingID != nil { draggingID = nil } }
        }
        .onDrop(of: [.plainText], delegate: StudioReorderDropDelegate(targetID: nil, model: model, draggingID: $draggingID))
        .background(Color.primary.opacity(0.03))
        .accessibilityLabel("Studios")
    }

    private func row(_ studio: Studio) -> some View {
        let selected = model.studioSidebarID == studio.id
        let attention = model.activeSessions.filter { $0.record.studioID == studio.id && Attention.shared.needsAttention($0) }.count
        return Button {
            draggingID = nil
            if let latest = model.chats(in: studio).first { model.selectedID = latest.id } else { model.studioSidebarID = studio.id }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "paintpalette").font(.caption).foregroundStyle(.secondary).frame(width: 14)
                Text(studio.name).font(.callout).lineLimit(1)
                Spacer(minLength: 2)
                if attention > 0 {
                    Text("\(attention)").font(.caption2.weight(.bold).monospacedDigit()).foregroundStyle(.white)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(Capsule().fill(Color.orange))
                }
            }
            .padding(.horizontal, 8).padding(.vertical, 6)
            .background(selected ? SessionMarks.selectedFill : .clear, in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(draggingID == studio.id ? 0.35 : 1.0)
        .onDrag {
            draggingID = studio.id
            return NSItemProvider(object: "studio-order:\(studio.id.uuidString)" as NSString)
        }
        .onDrop(of: [.plainText], delegate: StudioReorderDropDelegate(targetID: studio.id, model: model, draggingID: $draggingID))
        .help("\(studio.name) — drag to reorder")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .contextMenu {
            Button("New Claude Session") { model.askNewChat(in: studio, backend: .claude) }
            Button("New Codex Session") { model.askNewChat(in: studio, backend: .codex) }
            Divider()
            Button("Studio Instructions\u{2026}") { model.editingStudioInstructions = studio.id }
            Button("Tools\u{2026}") { model.editingStudioTools = studio.id }
            Button("Edit design.md") { studio.ensureDesignFile(); openForEditing(studio.designFile) }
            Button("Rename Studio\u{2026}") { rename(studio) }
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: studio.folder)]) }
            Button("Open Terminal Here") { model.openTerminal(at: studio.folder) }
            Divider()
            Button("Archive Studio") { model.archiveStudio(studio.id) }
        }
    }
}

/// A new session's name, asked first. Empty is fine: it's named from the first message.
struct NewSessionSheet: View {
    let request: AppModel.NewSessionRequest
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var useStudio = StudioClient.shared.active
    @State private var creating = false
    @State private var problem: String?
    @State private var previous: StudioCreation?
    @State private var operation = UUID()
    private var canChooseHost: Bool { request.sidechatOf == nil && Flavor.studioConfigured }

    /// Put on the Desk: the new thread carries a task there, named from the first message.
    @State private var putOnDesk = false
    /// Combined goal for that Desk task (what done looks like together).
    @State private var deskGoal = ""
    @FocusState private var focused: Bool

    private var parent: ChatSession? { request.sidechatOf.flatMap { id in model.sessions.first { $0.id == id } } }

    private var place: String {
        let agent = request.backend.map { " with \($0.label)" } ?? ""
        if let parent {
            let name = parent.record.projectFolder != nil ? parent.projectName : parent.title
            return "A Sidechat in \(name), with a context handoff from this session"
        }
        if let hub = model.hub(request.hubID) {
            let space = request.spaceFolder.map { " › " + URL(fileURLWithPath: $0).lastPathComponent } ?? ""
            return "In " + hub.name + space + agent
        }
        if let studio = model.studio(request.studio) { return "In \(studio.name)" + agent }
        if let cat = model.chatCategory(request.chatCategoryID) { return "In Chats \u{00B7} \(cat.name)" + agent }
        return "In Chats" + agent
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(parent == nil ? "New Session" : "New Sidechat").font(.headline)
            Text(place).font(.callout).foregroundStyle(.secondary)
            TextField("Name (optional)", text: $name)
                .textFieldStyle(.roundedBorder)
                .focused($focused)
                .onSubmit(start)
                .accessibilityLabel("Session name")
            Text(parent == nil ? "Leave it empty and it's named from your first message." : "Leave it empty and it's called Sidechat.")
                .font(.caption).foregroundStyle(.secondary)
            if canChooseHost {
                Picker("Run on", selection: $useStudio) {
                    Label("MacBook", systemImage: "laptopcomputer").tag(Flavor.onStudio)
                    Label("Mac Studio", systemImage: "macstudio").tag(!Flavor.onStudio)
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("new-session-host")
                .onChange(of: useStudio) { _, _ in problem = nil }
            }
            Toggle(isOn: $putOnDesk) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Put on the Desk")
                    Text("A task for it on the Desk, named from your first message.").font(.caption).foregroundStyle(.secondary)
                }
            }
            .toggleStyle(.checkbox)
            .accessibilityIdentifier("new-session-desk")
            if putOnDesk {
                VStack(alignment: .leading, spacing: 4) {
                    TextField("Our goal (optional — what does done look like together?)", text: $deskGoal)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(start)
                        .accessibilityLabel("Combined goal")
                        .accessibilityIdentifier("new-session-desk-goal")
                    Text("Your shared goal for this task, shown on its Desk card.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if let problem { Text(problem).font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            HStack {
                if creating { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Start") { start() }.keyboardShortcut(.defaultAction)
            }
        }
        .disabled(creating)
        .interactiveDismissDisabled(creating)
        .padding(20)
        .frame(width: 380)
        .onAppear { focused = true }
    }

    private func start() {
        guard !creating else { return }
        let client = StudioClient.shared
        if canChooseHost && useStudio {
            let choice = StudioCreation(title: name.trimmingCharacters(in: .whitespacesAndNewlines),
                backend: request.backend?.rawValue, studio: request.studio, category: request.chatCategoryID,
                hub: request.hubID, space: request.spaceFolder.map { ($0 as NSString).abbreviatingWithTildeInPath },
                desk: putOnDesk, goal: putOnDesk ? deskGoal : nil)
            // A retry of the same request uses the daemon's existing receipt.
            if previous != choice { operation = UUID(); previous = choice }
            creating = true
            problem = nil
            Task { @MainActor in
                defer { creating = false }
                do {
                    try await client.create(choice, operation: operation)
                    if model.showingChatsSidebar {
                        client.inChats = true
                        client.showDetails = false
                        model.selectedID = nil
                    }
                    dismiss()
                } catch StudioLinkError.rejected {
                    problem = "\(Flavor.otherComputer) couldn’t create the thread. Check that this location exists there and Chatterbox is up to date."
                } catch StudioLinkError.uncertain {
                    problem = "\(Flavor.otherComputer) didn’t confirm creation. Retry with the same name and settings to check for the original thread."
                } catch { problem = error.localizedDescription }
            }
            return
        }
        guard (request.hubID == nil || model.hub(request.hubID) != nil),
              (request.studio == nil || model.studio(request.studio) != nil),
              (request.sidechatOf == nil || parent != nil) else {
            problem = "That location is no longer available."
            return
        }
        if client.active { client.leave() }
        model.startNewSession(request, name: name, putOnDesk: putOnDesk, deskGoal: putOnDesk ? deskGoal : nil)
        dismiss()
    }
}

// MARK: - Chatterbox Sidebar Bottom Dock

/// The single docked project (Chatterbox) pinned at the bottom of the left sidebar above Archived.
/// Collapses to one compact line with a chevron that expands upward into the full
/// Chatterbox family card (main thread + sidechats, work threads, and worktrees).
struct ChatterboxProjectDock: View {
    @Environment(AppModel.self) private var model
    @Environment(\.readerStyle) private var readerStyle
    let menu: (ChatSession) -> AnyView
    var onDelete: ((ChatSession) -> Void)? = nil

    @AppStorage("chatterboxDockExpanded") private var expanded = true
    @State private var hoveredHeader = false
    @State private var hoveredHeaderBar = false

    private var root: ChatSession? { model.chatterboxProject }

    private func children(of root: ChatSession) -> [ChatSession] {
        var result: [ChatSession] = []
        result += model.sidechats(of: root)
        for branch in model.worktrees(of: root) {
            result.append(branch)
            result += model.sidechats(of: branch)
        }
        return result
    }

    var body: some View {
        if let root {
            let kids = children(of: root)
            let family = [root] + kids
            let anyWorking = family.contains(where: \.isRunning)
            let anyWaiting = family.contains(where: \.isWaitingOnYou)
            let anyUnread = family.contains { Attention.shared.unread.contains($0.id) }
            let anySelected = family.contains { $0.id == model.selectedID }

            VStack(alignment: .leading, spacing: 0) {
                if expanded {
                    expandedCard(root: root, kids: kids, anyWaiting: anyWaiting, anyWorking: anyWorking, anyUnread: anyUnread)
                } else {
                    collapsedBar(root: root, kidsCount: kids.count, anyWaiting: anyWaiting, anyWorking: anyWorking, anyUnread: anyUnread, anySelected: anySelected)
                }
            }
            .background(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(Color.primary.opacity(expanded ? 0.055 : 0.045))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(
                        anyWaiting ? Color.attention.opacity(0.65)
                        : anySelected ? Color.accentColor.opacity(0.45)
                        : Color.primary.opacity(0.11),
                        lineWidth: 1
                    )
            )
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("chatterbox-project-dock")
            #if DEBUG
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { SidebarDebug.chatterboxDock = $0 }
            #endif
        }
    }

    private func collapsedBar(root: ChatSession, kidsCount: Int, anyWaiting: Bool, anyWorking: Bool, anyUnread: Bool, anySelected: Bool) -> some View {
        HStack(spacing: 8) {
            Button { model.openInCurrentSidebar(root) } label: {
                HStack(spacing: 7) {
                    Image(root.record.provider.iconName)
                        .resizable().scaledToFit()
                        .frame(width: 13, height: 13)
                        .foregroundStyle(readerStyle.color(for: root))
                    Text(root.title)
                        .font(.callout.weight(.semibold))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if !root.queuedItems.isEmpty {
                        HStack(spacing: 2) {
                            Image(systemName: "clock").font(.system(size: 9))
                            Text("\(root.queuedItems.count)").font(.caption2.monospacedDigit())
                        }
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 5).padding(.vertical, 1.5)
                        .background(Capsule().fill(Color.primary.opacity(0.08)))
                    }
                    if kidsCount > 0 {
                        Text("\(kidsCount)")
                            .font(.caption2.weight(.semibold).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6).padding(.vertical, 1.5)
                            .background(Capsule().fill(Color.primary.opacity(0.08)))
                    }
                    statusGlyph(waiting: anyWaiting, working: anyWorking, unread: anyUnread, session: root)
                }
                .padding(.vertical, 7)
                .padding(.leading, 9)
                .padding(.trailing, 2)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .contextMenu { menu(root) }
            .help("Open \(root.title)")

            Button {
                withAnimation(.smooth(duration: 0.2)) { expanded = true }
            } label: {
                Image(systemName: "chevron.up")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.primary.opacity(hoveredHeader ? 0.11 : 0.06)))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.trailing, 6)
            .onHover { hoveredHeader = $0 }
            .help("Expand Chatterbox threads")
            .accessibilityLabel("Expand Chatterbox")
            .accessibilityIdentifier("chatterbox-dock-expand")
        }
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(anySelected ? SessionMarks.selectedFill.opacity(0.6) : Color.clear)
        )
    }

    private func expandedCard(root: ChatSession, kids: [ChatSession], anyWaiting: Bool, anyWorking: Bool, anyUnread: Bool) -> some View {
        let rootSelected = model.selectedID == root.id
        return VStack(alignment: .leading, spacing: 0) {
            // Header row: main Chatterbox thread; + and collapse appear cleanly on hover
            HStack(spacing: 6) {
                Button { model.openInCurrentSidebar(root) } label: {
                    HStack(spacing: 7) {
                        Image(root.record.provider.iconName)
                            .resizable().scaledToFit()
                            .frame(width: 14, height: 14)
                            .foregroundStyle(readerStyle.color(for: root))
                        VStack(alignment: .leading, spacing: 1) {
                            Text(root.title)
                                .font(.callout.weight(.semibold))
                                .lineLimit(1)
                            if let subtitle = subtitle(for: root) {
                                Text(subtitle)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        Spacer(minLength: 4)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .contextMenu { menu(root) }

                HStack(spacing: 6) {
                    if hoveredHeaderBar {
                        Button { model.newSidechat(of: root) } label: {
                            Image(systemName: "plus")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .frame(width: 22, height: 22)
                                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.primary.opacity(0.06)))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("New Sidechat in \(root.title)")
                        .accessibilityLabel("New Sidechat in \(root.title)")

                        Button {
                            withAnimation(.smooth(duration: 0.2)) {
                                hoveredHeaderBar = false
                                expanded = false
                            }
                        } label: {
                            Image(systemName: "chevron.down")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(.secondary)
                                .frame(width: 22, height: 22)
                                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.primary.opacity(hoveredHeader ? 0.11 : 0.06)))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .onHover { hoveredHeader = $0 }
                        .help("Collapse Chatterbox to a single line")
                        .accessibilityLabel("Collapse Chatterbox")
                        .accessibilityIdentifier("chatterbox-dock-collapse")
                    } else {
                        Text(ShortAge.string(since: root.lastActivity))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.tertiary)
                        statusGlyph(waiting: root.isWaitingOnYou, working: root.isRunning, unread: Attention.shared.unread.contains(root.id), session: root)
                    }
                }
                .frame(minHeight: 22)
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(rootSelected ? SessionMarks.selectedFill : Color.clear)
                    .needsYouBar(root.isWaitingOnYou)
            )
            .contentShape(Rectangle())
            .onHover { over in
                withAnimation(.easeInOut(duration: 0.14)) { hoveredHeaderBar = over }
            }
            .padding(4)

            if !kids.isEmpty {
                Divider()
                    .opacity(0.3)
                    .padding(.horizontal, 8)
                ScrollView {
                    VStack(alignment: .leading, spacing: 1) {
                        ForEach(kids) { child in
                            childRow(child, under: root)
                        }
                    }
                    .padding(.horizontal, 4)
                    .padding(.vertical, 4)
                }
                .frame(maxHeight: min(220, CGFloat(kids.count) * 30 + 10))
                .scrollIndicators(.automatic)
            }
        }
    }

    private func childRow(_ session: ChatSession, under root: ChatSession) -> some View {
        let selected = model.selectedID == session.id
        let isTemporary = session.record.sidechatOf != nil && session.record.workOf == nil && session.record.automationID == nil && session.record.archivedAt == nil
        let badge: String? = session.record.workOf != nil ? "Work" : session.record.worktreeOf != nil ? "Branch" : nil
        let glyph = session.record.worktreeOf != nil ? "arrow.triangle.branch"
            : session.record.workOf != nil ? "arrow.turn.down.right"
            : session.isSidequest ? "point.topleft.down.to.point.bottomright.curvepath"
            : "bubble.left.and.bubble.right"

        return HStack(spacing: 6) {
            Image(systemName: glyph)
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.tertiary)
                .frame(width: 12)
            Image(session.record.provider.iconName)
                .resizable().scaledToFit()
                .frame(width: 11, height: 11)
                .foregroundStyle(readerStyle.color(for: session))
            Text(session.title)
                .font(.caption.weight(selected ? .semibold : .regular))
                .lineLimit(1)
            Spacer(minLength: 4)
            if let badge {
                Text(badge)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            statusGlyph(waiting: session.isWaitingOnYou, working: session.isRunning, unread: Attention.shared.unread.contains(session.id), session: session)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(selected ? SessionMarks.selectedFill : Color.clear)
                .needsYouBar(session.isWaitingOnYou)
        )
        .contentShape(Rectangle())
        .onTapGesture { model.openInCurrentSidebar(session) }
        .modifier(TemporaryRowActions(
            enabled: isTemporary && onDelete != nil,
            id: session.id,
            archive: { withAnimation(.smooth(duration: 0.2)) { model.archive(session) } },
            delete: { onDelete?(session) }
        ))
        .contextMenu { menu(session) }
    }

    @ViewBuilder
    private func statusGlyph(waiting: Bool, working: Bool, unread: Bool, session: ChatSession) -> some View {
        if waiting {
            Image(systemName: "exclamationmark.circle.fill")
                .font(.system(size: 11))
                .foregroundStyle(Color.attention)
        } else if working {
            ActivitySpinner(color: readerStyle.color(for: session))
                .frame(width: 11, height: 11)
        } else if unread {
            Circle().fill(Color.accentColor).frame(width: 7, height: 7)
        }
    }

    private func subtitle(for session: ChatSession) -> String? {
        if session.isWaitingOnYou { return "Needs you" }
        if session.isRunning, let step = session.lastActionSummary, !step.isEmpty {
            return DeskStore.short(step, limit: 60)
        }
        return nil
    }
}
