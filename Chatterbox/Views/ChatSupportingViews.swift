import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct TypingIndicator: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TypingDots(animated: !reduceMotion)
            .frame(width: 26, height: 12)
            .padding(.vertical, 4)
    }
}

/// Three dots in a gentle wave, drawn and animated by Core Animation so SwiftUI does
/// no work per frame.
struct TypingDots: NSViewRepresentable {
    var animated: Bool

    func makeNSView(context: Context) -> NSView { DotsNSView(animated: animated) }
    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class DotsNSView: NSView {
        private var dots: [CALayer] = []

        init(animated: Bool) {
            super.init(frame: .zero)
            wantsLayer = true
            for i in 0..<3 {
                let dot = CALayer()
                dot.backgroundColor = NSColor.secondaryLabelColor.cgColor
                dot.cornerRadius = 3
                dot.opacity = 0.3
                layer?.addSublayer(dot)
                dots.append(dot)
                guard animated else { continue }
                let fade = CABasicAnimation(keyPath: "opacity")
                fade.fromValue = 0.3
                fade.toValue = 1
                let rise = CABasicAnimation(keyPath: "transform.translation.y")
                rise.fromValue = 0
                rise.toValue = 2.5
                let group = CAAnimationGroup()
                group.animations = [fade, rise]
                group.duration = 0.5
                group.autoreverses = true
                group.repeatCount = .infinity
                group.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                group.beginTime = CACurrentMediaTime() + Double(i) * 0.16
                dot.add(group, forKey: "wave")
            }
        }

        required init?(coder: NSCoder) { fatalError() }

        override func layout() {
            super.layout()
            for (i, dot) in dots.enumerated() {
                dot.frame = CGRect(x: CGFloat(i) * 10, y: bounds.midY - 3, width: 6, height: 6)
            }
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            effectiveAppearance.performAsCurrentDrawingAppearance {
                for dot in dots { dot.backgroundColor = NSColor.secondaryLabelColor.cgColor }
            }
        }
    }
}

/// A prompt waiting out the user's send-delay countdown, rendered with the selected countdown
/// animation style and Recall & Edit / Send Now actions underneath.
struct AttachmentChip: View {
    let attachment: Attachment
    var onAnnotate: (() -> Void)? = nil
    let onRemove: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            if let onAnnotate {
                Button(action: onAnnotate) {
                    HStack(spacing: 6) {
                        AttachmentThumbnail(attachment: attachment, size: 28)
                        Text(attachment.name).lineLimit(1).truncationMode(.middle).frame(maxWidth: 160, alignment: .leading)
                        Image(systemName: "pencil").font(.caption).foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Click to add notes")
            } else {
                AttachmentThumbnail(attachment: attachment, size: 28)
                Text(attachment.name).lineLimit(1).truncationMode(.middle).frame(maxWidth: 160, alignment: .leading)
            }
            Button(action: onRemove) { Image(systemName: "xmark.circle.fill") }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Remove")
        }
        .font(.callout)
        .padding(.leading, 4)
        .padding(.trailing, 8)
        .padding(.vertical, 4)
        .background(RoundedRectangle(cornerRadius: 8).fill(.quaternary.opacity(0.7)))
    }
}

/// The mode button under the message box and its popover: each mode with its description,
/// a Recommended badge, and number keys to pick one.
struct ModePicker: View {
    let modes: [PermissionMode]
    let current: PermissionMode
    let header: String
    let showsIcons: Bool
    var readOnlyLocked = false
    /// Bumped by Chat → Choose Mode (⌘⇧P) to toggle the popover.
    var openRequest = 0
    var handlesKeyboardRequest: () -> Bool = { true }
    let onSelect: (String) -> Void
    @State private var isOpen = false

    var body: some View {
        if readOnlyLocked {
            HStack(spacing: 5) {
                Image(systemName: "eye")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 12, height: 12)
                Text("Read-only")
            }
            .foregroundStyle(.secondary)
            .help("Sidechats are read-only so they can't conflict with the parent thread's files. Draft plans here and send them upstream.")
            .accessibilityLabel("Read-only sidechat")
        } else {
            Button { isOpen.toggle() } label: {
                HStack(spacing: 3) {
                    HStack(spacing: 6) {
                        Image(systemName: current.systemImage)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 12, height: 12)
                        Text(current.title)
                    }
                    Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold))
                }
                .foregroundStyle(current.isUnrestricted ? Color.orange : Color.secondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("\(current.title): \(current.detail). Click to change (\u{2318}\u{21E7}P).")
            .onChange(of: openRequest) {
                if isOpen || handlesKeyboardRequest() { isOpen.toggle() }
            }
            .popover(isPresented: $isOpen, arrowEdge: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(header)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 10)
                        .padding(.bottom, 4)
                    ForEach(Array(modes.enumerated()), id: \.element.id) { index, mode in
                        ModeRow(mode: mode, number: index + 1, isCurrent: mode.id == current.id, showsIcon: showsIcons) {
                            onSelect(mode.id)
                            isOpen = false
                        }
                    }
                }
                .padding(10)
                .frame(width: 380)
            }
        }
    }
}

struct ModeRow: View {
    let mode: PermissionMode
    let number: Int
    let isCurrent: Bool
    let showsIcon: Bool
    let select: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: select) {
            HStack(alignment: .center, spacing: 10) {
                if showsIcon {
                    Image(systemName: mode.systemImage)
                        .font(.system(size: 15))
                        .frame(width: 20)
                }
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(mode.title).font(.body)
                        if mode.isRecommended {
                            Text("Recommended")
                                .font(.caption)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(RoundedRectangle(cornerRadius: 4).fill(.quaternary))
                                .foregroundStyle(.secondary)
                        }
                    }
                    Text(mode.detail)
                        .font(.callout)
                        .foregroundStyle(mode.isUnrestricted ? AnyShapeStyle(Color.orange.opacity(0.85)) : AnyShapeStyle(.secondary))
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                if isCurrent {
                    Image(systemName: "checkmark").foregroundStyle(Color.highlight)
                }
                Text("\(number)")
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
            .foregroundStyle(mode.isUnrestricted ? Color.orange : Color.primary)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 6).fill(hovering ? Color.primary.opacity(0.08) : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .keyboardShortcut(KeyEquivalent(Character("\(number)")), modifiers: [])
    }
}

/// The project's GitHub repo in the toolbar: branch and sync state, with links out.
struct RepoChip: View {
    let repo: String
    let remote: GitRemote
    let status: GitStatus
    let folder: String
    let onSelectRemote: (String) -> Void
    let onShowIssues: () -> Void

    private var web: URL { URL(string: "https://github.com/\(repo)")! }

    private var syncText: String {
        var parts: [String] = []
        if let ahead = status.ahead, ahead > 0 { parts.append("\u{2191}\(ahead)") }
        if let behind = status.behind, behind > 0 { parts.append("\u{2193}\(behind)") }
        return parts.joined(separator: " ")
    }

    var body: some View {
        Menu {
            Button("Open on GitHub") { NSWorkspace.shared.open(web) }
            if let branch = status.branch {
                Button("Open Branch \u{201C}\(branch)\u{201D}") {
                    NSWorkspace.shared.open(web.appendingPathComponent("tree").appendingPathComponent(branch))
                }
            }
            Button("Issues\u{2026}") { onShowIssues() }
            Button("Issues on GitHub") { NSWorkspace.shared.open(web.appendingPathComponent("issues")) }
            Button("Pull Requests") { NSWorkspace.shared.open(web.appendingPathComponent("pulls")) }
            Divider()
            Button("Copy Clone URL") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(remote.url, forType: .string)
            }
            Button(GitStatusStore.shared.fetching.contains(folder) ? "Checking GitHub\u{2026}" : "Check for Updates") {
                Task { await GitStatusStore.shared.refresh(folder, fetch: true) }
            }
            let github = status.remotes.filter { $0.repo != nil }
            if github.count > 1 {
                Divider()
                Picker("Remote", selection: Binding(get: { remote.name }, set: onSelectRemote)) {
                    ForEach(github, id: \.name) { Text("\($0.name) (\($0.repo ?? ""))").tag($0.name) }
                }
            }
        } label: {
            ToolbarLabel([repo, status.branch, syncText.isEmpty ? nil : syncText, status.mainDriftText].compactMap { $0 }.joined(separator: " \u{00B7} "),
                         systemImage: "arrow.triangle.branch")
        }
        .help(helpText)
    }

    private var helpText: String {
        var text = "\(repo) on GitHub (remote \u{201C}\(remote.name)\u{201D})"
        if let branch = status.branch { text += ", branch \(branch)" }
        if let ahead = status.ahead, let behind = status.behind {
            text += ". \(ahead) to push, \(behind) to pull"
        } else {
            text += ". No upstream branch"
        }
        if let main = status.mainRef, let ahead = status.aheadOfMain, let behind = status.behindMain {
            text += ". Against \(main): \(ahead) commit\(ahead == 1 ? "" : "s") not on it, \(behind) on it not here"
            if let since = status.divergedAt { text += ", split off \(since.formatted(.relative(presentation: .named)))" }
        }
        return text + "."
    }
}

/// A toolbar menu's icon and title with a gap between them. The toolbar restyles a `Label`
/// (ignoring any label style), so this is a plain row it leaves alone.
struct ToolbarLabel: View {
    let title: String
    let systemImage: String

    init(_ title: String, systemImage: String) {
        self.title = title
        self.systemImage = systemImage
    }

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: systemImage)
            Text(title).lineLimit(1)
        }
    }
}

/// Icon then title with a little breathing room, for status controls.
struct SpacedLabelStyle: LabelStyle {
    var spacing: CGFloat = 6

    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: spacing) {
            configuration.icon
            configuration.title
        }
    }
}

/// Lays its content out at exactly the width it's offered, so the content's own minimum
/// never travels up to the column (the navigation split takes a column's minimum as a hard
/// floor and lays out past the window's edges when the window is narrower). Its height is
/// the content's, measured no narrower than the chat's minimum so a tiny probe doesn't wrap
/// text into a tall answer.
/// A right panel's widths.
struct InspectorSize: Equatable {
    var minimum: CGFloat
    var ideal: CGFloat
    var maximum: CGFloat
}

/// The main-window chat's right panel, so the window's sidebar makes room for it.
struct MainInspectorKey: PreferenceKey {
    static let defaultValue: InspectorSize? = nil
    static func reduce(value: inout InspectorSize?, nextValue: () -> InspectorSize?) { value = value ?? nextValue() }
}

struct FlexibleWidth: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let content = subviews.first else { return .zero }
        let measured = content.sizeThatFits(ProposedViewSize(width: proposal.width.map { max($0, ChatView.minWidth) },
                                                             height: nil))
        return CGSize(width: proposal.width ?? measured.width, height: measured.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        // Match measurement: a finite height redistributes image rows and can draw the
        // final messages past the scroll document's measured bottom.
        subviews.first?.place(at: CGPoint(x: bounds.midX, y: bounds.minY), anchor: .top,
                              proposal: ProposedViewSize(width: max(bounds.width, ChatView.minWidth), height: nil))
    }
}

/// Claude | Codex on an empty chat. A system segmented control always takes the macOS accent
/// color (blue); this one marks the choice in the text color instead: white in dark mode.
struct AgentSwitch: View {
    let selection: Backend
    let onSelect: (Backend) -> Void

    var body: some View {
        HStack(spacing: 2) {
            ForEach(Backend.allCases) { backend in
                let selected = backend == selection
                Button { onSelect(backend) } label: {
                    Text(backend.label)
                        .font(.callout.weight(.medium))
                        .frame(width: 96, height: 24)
                        .foregroundStyle(selected ? Color.onHighlight : Color.primary)
                        .background(RoundedRectangle(cornerRadius: 6).fill(selected ? Color.primary : Color.clear))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.08)))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Model")
    }
}

/// A run of steps (tools, notes, thinking) folded into one row, like a thought: "18 steps ·
/// 4m 12s". While the agent works it shows the step it's on.
struct StepGroup<Row: View>: View {
    let steps: [DisplayItem]
    let seconds: Int?
    let isActive: Bool
    @Binding var expanded: Bool
    @ViewBuilder let row: (DisplayItem) -> Row

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button { withAnimation(.easeOut(duration: 0.15)) { expanded.toggle() } } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                    Image(systemName: isActive ? "ellipsis" : "checklist")
                    Text(title)
                    if isActive, !expanded, let current = steps.last(where: { $0.kind == .tool || $0.kind == .assistant }) {
                        Text(ContentView.plainPreview(current.text))
                            .lineLimit(1)
                            .foregroundStyle(.tertiary)
                    }
                }
                .font(.callout)
                .foregroundStyle(.secondary)
                .shimmering(isActive)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if expanded {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(steps) { row($0) }
                }
                .padding(.leading, 18)
                .padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var title: String {
        let count = steps.count == 1 ? "1 step" : "\(steps.count) steps"
        if isActive { return "Working \u{00B7} " + count }
        return seconds.map { count + " \u{00B7} " + ChatSession.durationText($0) } ?? count
    }
}

/// A remembered row count; a class so filling it in during a render doesn't re-render.
final class EarlierCount {
    var key = ""
    var value: Int?
}

/// Permissions and context share the left edge; the model control stays right.
/// Wrap the model onto a second row if the two sides cannot fit together.
struct DoubleClickCatcher: NSViewRepresentable {
    let action: () -> Void
    func makeNSView(context: Context) -> CatcherView { CatcherView() }
    func updateNSView(_ view: CatcherView, context: Context) { view.action = action }

    final class CatcherView: NSView {
        var action: (() -> Void)?
        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2 { action?() } else { super.mouseDown(with: event) }
        }
    }
}

/// Slim vertical dot rail along the left edge of the session transcript.
/// Each dot represents a prompt/response turn (oldest at top, newest at bottom):
/// hollow dots are earlier unloaded turns, filled dots are currently shown turns.
/// Hovering previews that turn's prompt; clicking loads all turns back to it and jumps there.
struct TurnDotsRail: View {
    let turns: [RuntimeTurnSummary]
    let firstShownIndex: Int
    let loadingTurnID: UUID?
    let availableHeight: CGFloat
    let accent: Color
    let onSelect: (RuntimeTurnSummary) -> Void

    @State private var hoveredID: UUID? = nil

    private struct DotEntry: Identifiable {
        let number: Int // 1-based turn number
        let arrayIndex: Int
        let turn: RuntimeTurnSummary
        var id: UUID { turn.id }
    }

    private var firstShownTurnArrayIndex: Int {
        turns.firstIndex(where: { $0.index >= firstShownIndex }) ?? max(0, turns.count - 1)
    }

    private var entries: [DotEntry] {
        let maxDots = max(12, min(42, Int((max(240, availableHeight) - 120) / 11)))
        guard turns.count > maxDots else {
            return turns.enumerated().map { DotEntry(number: $0.offset + 1, arrayIndex: $0.offset, turn: $0.element) }
        }
        var picked = Set<Int>([0, turns.count - 1, firstShownTurnArrayIndex, max(0, firstShownTurnArrayIndex - 1)])
        let step = Double(turns.count - 1) / Double(maxDots - 1)
        for slot in 0..<maxDots {
            let idx = min(turns.count - 1, max(0, Int((Double(slot) * step).rounded())))
            picked.insert(idx)
        }
        return picked.sorted().map { DotEntry(number: $0 + 1, arrayIndex: $0, turn: turns[$0]) }
    }

    var body: some View {
        let shownStartIdx = firstShownTurnArrayIndex
        let list = entries
        let dotRowHeight: CGFloat = list.count > 28 ? 9 : 11
        VStack(spacing: 0) {
            ForEach(list) { entry in
                let isShown = entry.turn.index >= firstShownIndex
                let isHovered = hoveredID == entry.id
                let isLoading = loadingTurnID == entry.id
                let turnsToLoad = max(0, shownStartIdx - entry.arrayIndex)
                Button {
                    onSelect(entry.turn)
                } label: {
                    ZStack {
                        if isHovered || isLoading {
                            Circle()
                                .fill(accent.opacity(0.22))
                                .frame(width: 14, height: 14)
                        }
                        if isHovered || isLoading {
                            Circle()
                                .fill(accent)
                                .frame(width: 7.5, height: 7.5)
                        } else if isShown {
                            Circle()
                                .fill(Color.primary.opacity(0.48))
                                .frame(width: 5, height: 5)
                        } else {
                            Circle()
                                .strokeBorder(Color.primary.opacity(0.36), lineWidth: 1.15)
                                .frame(width: 5, height: 5)
                        }
                    }
                    .frame(width: 16, height: dotRowHeight)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("turnDot-\(entry.number)")
                .accessibilityLabel("Turn \(entry.number) of \(turns.count): \(entry.turn.preview)")
                .onHover { inside in
                    if inside {
                        hoveredID = entry.id
                    } else if hoveredID == entry.id {
                        hoveredID = nil
                    }
                }
                .overlay(alignment: .leading) {
                    if isHovered || isLoading {
                        hoverPreview(entry: entry, isShown: isShown, isLoading: isLoading, turnsToLoad: turnsToLoad)
                            .offset(x: 20)
                            .allowsHitTesting(false)
                    }
                }
            }
        }
        .padding(.vertical, 6)
        .background {
            Capsule()
                .fill(Color.primary.opacity(hoveredID != nil ? 0.06 : 0))
                .frame(width: 16)
        }
        .animation(.easeOut(duration: 0.12), value: hoveredID)
        .accessibilityIdentifier("turnDotsRail")
    }

    private func hoverPreview(entry: DotEntry, isShown: Bool, isLoading: Bool, turnsToLoad: Int) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text("Turn \(entry.number) of \(turns.count)")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 8)
                if isLoading {
                    Text("Loading…")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(accent)
                } else if !isShown {
                    Text("Load \(turnsToLoad) \(turnsToLoad == 1 ? "turn" : "turns")")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(accent)
                } else {
                    Text("Shown")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
            Text(entry.turn.preview)
                .font(.caption)
                .foregroundStyle(.primary)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(width: 240, alignment: .leading)
        .fixedSize(horizontal: true, vertical: true)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.14)))
        .shadow(color: .black.opacity(0.18), radius: 8, y: 2)
    }
}
