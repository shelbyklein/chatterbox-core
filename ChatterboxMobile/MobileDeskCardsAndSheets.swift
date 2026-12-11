import PhotosUI
import SwiftUI

struct DeskWaitingCard: View {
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

    private var decides: Bool { item.kind == "approval" || item.kind == "plan" || item.kind == "scope" }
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
                ApprovalPanel(context: context, ask: item.text, command: item.detail, isPlan: item.kind == "plan",
                              isScope: item.kind == "scope", allowForSessionOption: item.kind != "scope", busy: busy,
                              identifier: { $0 == "open-card" ? "desk-waiting-\(id)" : "desk-\($0)-\(id)" },
                              decide: decide, taps: { taps($0) }, open: open)
                    .accessibilityAction(named: "Silence", silence)
                HStack(spacing: 6) {
                    Button(action: taps(open)) { Label("Open", systemImage: "arrow.up.forward") }
                        .buttonStyle(.bordered)
                        .accessibilityLabel("Open")
                        .accessibilityIdentifier("desk-open-\(id)")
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
                        if let draftTitle = item.draftTitle, !draftTitle.isEmpty {
                            MobileDeskDraftReadyPill(title: draftTitle)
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
struct DeskSilencedList: View {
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

/// Compact model glyph for unified Desk cards on iOS.
struct MobileDeskProviderGlyph: View {
    let session: Companion.ChatSummary
    var size: CGFloat = 13

    var body: some View {
        if session.bedrockModel != nil {
            Image(systemName: "cloud.fill")
                .resizable().scaledToFit().frame(width: size, height: size)
                .foregroundStyle(MobileConversationStyle.accent(for: "bedrock"))
        } else {
            Image((Backend(rawValue: session.backend) ?? .claude).iconName)
                .resizable().scaledToFit().frame(width: size, height: size)
                .foregroundStyle(MobileConversationStyle.accent(for: session.backend))
        }
    }
}

/// A session working now: unified single-box card matching Mac; a tap opens it.
struct DeskWorkingCard: View {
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
        let displayTitle = Companion.deskTitle(item.title, task: item.taskText)
        let timestamp = item.since ?? session?.updatedAt
        VStack(alignment: .leading, spacing: 8) {
            Button(action: open) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        if let place = item.place { DeskPlaceTag(name: place) }
                        HStack(spacing: 4) {
                            if stale {
                                Image(systemName: "clock").font(.caption2).foregroundStyle(Color.metadata)
                            } else {
                                ProgressView().controlSize(.mini)
                            }
                            Text(stale ? "Last seen" : "Working")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(stale ? Color.metadata : .blue)
                        }
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Capsule().fill((stale ? Color.secondary : Color.blue).opacity(0.14)))
                        Spacer(minLength: 4)
                        if let session { MobileDeskProviderGlyph(session: session) }
                        if let timestamp {
                            Text(MobileDeskView.ago(timestamp))
                                .font(.caption)
                                .foregroundStyle(Color.metadata)
                                .lineLimit(1)
                        }
                    }
                    Text(displayTitle)
                        .font(.body.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(3)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if let activity = item.activity, !activity.isEmpty {
                        Text(activity)
                            .font(.footnote)
                            .foregroundStyle(Color.metadata)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(displayTitle), \(stale ? "last seen working" : "working")\(item.activity.map { ": " + $0 } ?? "")")
            .accessibilityHint("Opens the session")
            .accessibilityIdentifier("desk-working-\(item.id.uuidString)")

            if let goal = item.goal, !goal.isEmpty {
                MobileDeskGoalLine(goal: goal, edit: editGoal)
                    .accessibilityIdentifier("desk-goal-\(item.id.uuidString)")
            }
            MobileDeskSourceLine(id: (item.task ?? item.id).uuidString, origin: item.origin, check: item.check, writeBack: writeBack)
        }
        .deskCard()
        .contextMenu {
            Button("Open", systemImage: "arrow.up.forward.square", action: open)
            if let editGoal { Button(item.goal == nil ? "Set Goal…" : "Edit Goal…", systemImage: "target", action: editGoal) }
            if let unlink { Button("Unlink Task", systemImage: "link", action: unlink) }
        }
    }
}

/// An active ongoing task: unified single-box card matching To do / Waiting / Done.
/// Tap card body to open session; ✓ marks complete; ··· holds Waiting / Sync / Silence.
struct DeskReadyCard: View {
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
    var wait: (() -> Void)? = nil

    var body: some View {
        DeskSwipe(action: .complete, id: item.id.uuidString, enabled: swipes, perform: complete) { taps in card(taps) }
    }

    private func card(_ taps: DeskSwipeTaps) -> some View {
        let session = store.deskSession(item.id)
        let displayTitle = Companion.deskTitle(item.title, task: item.taskText)
        let summary = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return VStack(alignment: .leading, spacing: 8) {
            Button(action: taps(open)) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        if let place = item.place { DeskPlaceTag(name: place) }
                        Spacer(minLength: 4)
                        if let session { MobileDeskProviderGlyph(session: session) }
                        Text(MobileDeskView.ago(session?.updatedAt ?? item.finishedAt))
                            .font(.caption)
                            .foregroundStyle(Color.metadata)
                            .lineLimit(1)
                    }
                    Text(displayTitle)
                        .font(.body.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(3)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if !summary.isEmpty && summary.caseInsensitiveCompare(displayTitle) != .orderedSame {
                        Text(summary)
                            .font(.footnote)
                            .foregroundStyle(Color.metadata)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if let draftTitle = item.draftTitle, !draftTitle.isEmpty {
                        MobileDeskDraftReadyPill(title: draftTitle)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAction(named: "Open", open)
            .accessibilityAction(named: "Mark Complete", complete)
            .accessibilityAction(named: "Silence", silence)
            .accessibilityIdentifier("desk-ready-open-\(item.id.uuidString)")

            if let reason = item.suggestedDoneReason, !reason.isEmpty {
                MobileDeskSuggestDoneBanner(reason: reason, markDone: taps(complete))
            }
            MobileDeskSourceLine(id: (item.task ?? item.id).uuidString, origin: item.origin, check: item.check,
                                 writeBack: writeBack, taps: { taps($0) })

            HStack(spacing: 6) {
                Menu {
                    Button("Open", systemImage: "arrow.up.forward.square", action: taps(open))
                    if let wait { Button("Waiting for response", systemImage: "ellipsis.bubble", action: taps(wait)) }
                    if let hold { Button("Move to Waiting", systemImage: "clock", action: taps(hold)) }
                    if let sync { Button("Sync Updates", systemImage: "arrow.triangle.2.circlepath", action: taps(sync)) }
                    if let editGoal { Button(item.goal == nil ? "Set Goal…" : "Edit Goal…", systemImage: "target", action: taps(editGoal)) }
                    if let unlink { Button("Unlink Task", systemImage: "link", action: taps(unlink)) }
                    Divider()
                    Button("Silence", systemImage: "bell.slash", action: taps(silence))
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color.metadata)
                        .frame(width: 28, height: 26)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("More actions")
                .accessibilityIdentifier("desk-ready-menu-\(item.id.uuidString)")

                Spacer(minLength: 0)

                Button(action: taps(complete)) {
                    Image(systemName: "checkmark").font(.caption.weight(.bold)).padding(.horizontal, 4)
                }
                .buttonStyle(.borderedProminent)
                .tint(.green)
                .controlSize(.small)
                .accessibilityLabel("Mark Complete")
                .accessibilityIdentifier("desk-complete-\(item.id.uuidString)")
            }
        }
        .deskCard()
        .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: 16, style: .continuous))
        .contextMenu {
            Button("Open", systemImage: "arrow.up.forward.square", action: open)
            if let editGoal { Button(item.goal == nil ? "Set Goal…" : "Edit Goal…", systemImage: "target", action: editGoal) }
            if let sync { Button("Sync Updates", systemImage: "arrow.triangle.2.circlepath", action: sync) }
            if let wait { Button("Waiting for response", systemImage: "ellipsis.bubble", action: wait) }
            if let hold { Button("Move to Waiting", systemImage: "clock", action: hold) }
            Button("Mark Complete", systemImage: "checkmark.circle", action: complete)
            if let unlink { Button("Unlink Task", systemImage: "link", action: unlink) }
            Button("Silence", systemImage: "bell.slash", action: silence)
        }
        .accessibilityIdentifier("desk-ready-\(item.id.uuidString)")
    }
}

/// A task completed this week: unified compact card matching Mac; Reopen brings it back.
struct DeskDoneCard: View {
    let item: Companion.DeskDone
    let busy: Bool
    var swipes = false
    let reopen: () -> Void
    let dismiss: () -> Void
    var writeBack: (() -> Void)? = nil

    var body: some View {
        DeskSwipe(action: .dismiss, id: item.id.uuidString, enabled: swipes, fullSwipe: true, perform: dismiss) { taps in
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    if let place = item.place { DeskPlaceTag(name: place) }
                    Text(MobileDeskView.ago(item.completedAt))
                        .font(.caption)
                        .foregroundStyle(Color.metadata)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Button("Reopen", action: taps(reopen))
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .disabled(busy)
                        .accessibilityIdentifier("desk-reopen-\(item.id.uuidString)")
                    Button(action: taps(dismiss)) {
                        Image(systemName: "xmark")
                            .font(.caption2.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(busy)
                    .accessibilityLabel("Dismiss")
                    .accessibilityHint("Removes this card from Done while keeping its archived session")
                    .accessibilityIdentifier("desk-dismiss-\(item.id.uuidString)")
                }
                Text(item.title)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Color.metadata)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("desk-done-\(item.id.uuidString)")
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
struct DeskSwipe<Content: View>: View {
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
struct DeskRequestCard: View {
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
                if let link { Button("Link a Thread…", systemImage: "link", action: link) }
                if let sync { Button("Sync Updates", systemImage: "arrow.triangle.2.circlepath", action: sync) }
                if let editGoal { Button(request.goal == nil ? "Set Goal…" : "Edit Goal…", systemImage: "target", action: editGoal) }
                if let wait { Button("Waiting for response", systemImage: "ellipsis.bubble", action: wait) }
                if let hold { Button("Move to Waiting", systemImage: "clock", action: hold) }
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
struct MobileDeskStartSheet: View {
    let request: Companion.DeskRequest
    @State var place: Companion.DeskPlace
    var placeChanged = false
    /// A place picked here, for the card too.
    let changed: (Companion.DeskPlace) -> Void
    let start: (Companion.DeskStartRequest, String) -> Void
    @Environment(MobileStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    /// Sessions in the place (best matches first, then every other open session); nil while they load.
    @State private var threads: [Companion.DeskThread]?
    @State private var threadSearch = ""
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

    /// Sessions shown in the Start sheet: when searching, every matching open session in the place;
    /// otherwise the top 5 suggested matches (plus any non-top-5 session picked from search).
    private var visibleThreads: [Companion.DeskThread] {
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

    /// "Continue in" each session in this place (searchable across all open sessions), then a new session.
    @ViewBuilder private var threadSection: some View {
        if threads == nil {
            Section {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Looking for this work in \(place.name)\u{2026}").foregroundStyle(.secondary)
                }
            }
        } else if let threads, !threads.isEmpty {
            let shown = visibleThreads
            let searching = !threadSearch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let showSearch = searching || threads.count > 3 || threads.contains(where: { $0.match == "other" })
            Section {
                if showSearch {
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                        TextField("Search \(threads.count) session\(threads.count == 1 ? "" : "s")\u{2026}", text: $threadSearch)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .accessibilityIdentifier("desk-start-thread-search")
                        if !threadSearch.isEmpty {
                            Button { threadSearch = "" } label: {
                                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                            }.buttonStyle(.plain)
                        }
                    }
                }
                if shown.isEmpty, searching {
                    Text("No matching sessions in \(place.name).")
                        .font(.footnote).foregroundStyle(.secondary)
                } else {
                    ForEach(shown) { thread in
                        choice("Continue in \(thread.title)", detail: [thread.task.map { "Its task \u{201C}\($0)\u{201D} goes back to To do" },
                                                                        thread.isRunning ? "Working now; it goes next" : nil, thread.detail].compactMap { $0 }.joined(separator: " \u{00B7} "),
                               isOn: continuing == thread.id, id: "desk-thread-\(thread.id.uuidString)") { continuing = thread.id }
                    }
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

    /// The place's sessions (best matches first, then every other open session), and the model; picks start over.
    private func load() async {
        picks = .init(); browsing = nil; options = nil; base = nil; threads = nil; threadSearch = ""; continuing = nil
        // A new session's model while the sessions load; choosing a session follows it.
        async let models: Void = follow()
        // An older Mac offers none: a new session, as before.
        let all = (try? await store.deskAllThreads(request.id, place: place)) ?? []
        let found = all.isEmpty ? ((try? await store.deskThreads(request.id, place: place)) ?? []) : all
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
struct MobileDeskPlacePicker: View {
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
struct DeskTaskLine: View {
    let text: String
    var body: some View {
        Label { Text(text).lineLimit(2) } icon: { Image(systemName: "checklist") }
            .font(.footnote).foregroundStyle(Color.metadata)
    }
}

/// Link a thread (from a To do card): every thread already in the task's place, best matches
/// first; picking one links the task to it. One carrying another task asks first, since that
/// task goes back to To do.
struct MobileDeskLinkSheet: View {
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
struct MobileDeskSourceLine: View {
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
struct MobileDeskConfidenceLine: View {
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
struct MobileDeskAutoStartedTag: View {
    var body: some View {
        Label("Started automatically", systemImage: "bolt.fill")
            .font(.caption.weight(.medium)).foregroundStyle(Color.metadata)
    }
}

/// A Desk card's title as its accordion header: a tap opens or closes the rest of the card.
/// `mark`: a small purple symbol by the title (a held card waiting for a response).
struct MobileDeskCardTitle: View {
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

struct MobileDeskHeldCard: View {
    @Environment(MobileStore.self) private var store
    let item: Companion.DeskHeld
    let busy: Bool
    let resume: () -> Void
    var open: (() -> Void)?
    var sync: (() -> Void)? = nil
    /// Switches why it's waiting: true for waiting for a response.
    var setWaiting: ((Bool) -> Void)? = nil
    var changePlace: (() -> Void)? = nil
    var editGoal: (() -> Void)? = nil
    var markDone: (() -> Void)? = nil
    private var heldSession: Companion.ChatSummary? { item.chatID.flatMap { store.deskSession($0) } }

    var body: some View {
        let note = item.note?.trimmingCharacters(in: .whitespacesAndNewlines)
        VStack(alignment: .leading, spacing: 8) {
            Button {
                resume()
                open?()
            } label: {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        if let place = item.place { DeskPlaceTag(name: place) }
                        if item.isWaitingForResponse {
                            Label("Reply", systemImage: "ellipsis.bubble")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.purple)
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(Capsule().fill(Color.purple.opacity(0.14)))
                                .accessibilityIdentifier("desk-held-label-" + item.id.uuidString)
                        }
                        Spacer(minLength: 4)
                        if let session = heldSession { MobileDeskProviderGlyph(session: session) }
                        Text(MobileDeskView.ago(heldSession?.updatedAt ?? item.heldAt))
                            .font(.caption)
                            .foregroundStyle(Color.metadata)
                            .lineLimit(1)
                    }
                    Text(item.text)
                        .font(.body.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(3)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if let note, !note.isEmpty, note.caseInsensitiveCompare(item.text) != .orderedSame {
                        Text(note)
                            .font(.footnote)
                            .foregroundStyle(Color.metadata)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Resumes and opens its session")
            .accessibilityIdentifier("desk-resume-" + item.id.uuidString)

            if let reason = item.suggestedDoneReason, !reason.isEmpty, let markDone {
                MobileDeskSuggestDoneBanner(reason: reason, markDone: markDone)
            }

            HStack(spacing: 6) {
                Button("Resume", action: resume)
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                Menu {
                    if let open {
                        Button("Open Session", systemImage: "arrow.up.forward.square") { resume(); open() }
                    }
                    if let sync { Button("Sync Updates", systemImage: "arrow.triangle.2.circlepath", action: sync) }
                    if let editGoal { Button(item.goal == nil ? "Set Goal…" : "Edit Goal…", systemImage: "target", action: editGoal) }
                    if let setWaiting {
                        if item.isWaitingForResponse { Button("Mark as Paused", systemImage: "pause.circle") { setWaiting(false) } }
                        else { Button("Waiting for Response", systemImage: "ellipsis.bubble") { setWaiting(true) } }
                    }
                    if let changePlace {
                        Divider()
                        Button("Tag Studio or Project", systemImage: "tag", action: changePlace)
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color.metadata)
                        .frame(width: 28, height: 26)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("More actions")

                Spacer(minLength: 0)

                if let markDone {
                    Button(action: markDone) {
                        Image(systemName: "checkmark").font(.caption.weight(.bold)).padding(.horizontal, 4)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.green)
                    .controlSize(.small)
                    .accessibilityLabel("Mark Done")
                }
            }
        }
        .deskCard()
        .contextMenu {
            if let editGoal { Button(item.goal == nil ? "Set Goal…" : "Edit Goal…", systemImage: "target", action: editGoal) }
            if let sync { Button("Sync Updates", systemImage: "arrow.triangle.2.circlepath", action: sync) }
            Button("Resume Without Opening", systemImage: "play.circle", action: resume)
            if let setWaiting {
                if item.isWaitingForResponse { Button("Mark as Paused", systemImage: "pause.circle") { setWaiting(false) } }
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
struct MobileDeskGoalLine: View {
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
struct MobileDeskGoalSheet: View {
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
struct SwipeRecognizer<G: Gesture>: ViewModifier {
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
struct SidewaysPan: UIGestureRecognizerRepresentable {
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

struct MobileDeskAgentMetaLine: View {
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

struct MobileDeskSuggestDoneBanner: View {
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

struct MobileDeskDraftReadyPill: View {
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
