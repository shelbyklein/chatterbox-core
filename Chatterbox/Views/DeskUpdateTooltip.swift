import AppKit
import SwiftUI

/// Visual status badge for a Desk task, used by the animated toolbar tooltip.
enum DeskStatusBadge: String, Equatable, Sendable {
    case todo
    case working
    case needsYou
    case ready
    case waiting
    case done

    var label: String {
        switch self {
        case .todo: "To do"
        case .working: "Working"
        case .needsYou: "Needs you"
        case .ready: "Ready"
        case .waiting: "Waiting for response"
        case .done: "Done"
        }
    }

    /// Compact label for the fixed-width transition pills inside the tooltip.
    var pillLabel: String {
        switch self {
        case .waiting: "Waiting"
        default: label
        }
    }

    var symbol: String {
        switch self {
        case .todo: "tray.and.arrow.down.fill"
        case .working: "sparkles"
        case .needsYou: "exclamationmark.circle.fill"
        case .ready: "checkmark.circle.fill"
        case .waiting: "pause.circle.fill"
        case .done: "checkmark.seal.fill"
        }
    }

    var color: Color {
        switch self {
        case .todo: .blue
        case .working: .purple
        case .needsYou: .orange
        case .ready: .teal
        case .waiting: .indigo
        case .done: .green
        }
    }

    var nsColor: NSColor {
        switch self {
        case .todo: .systemBlue
        case .working: .systemPurple
        case .needsYou: .systemOrange
        case .ready: .systemTeal
        case .waiting: .systemIndigo
        case .done: .systemGreen
        }
    }
}

/// One detected Desk task update or status move, displayed in the animated toolbar tooltip.
struct DeskUpdateEvent: Identifiable, Equatable, Sendable {
    let id: UUID
    let itemID: UUID
    let chatID: UUID?
    let title: String
    let place: String?
    let fromStatus: DeskStatusBadge?
    let toStatus: DeskStatusBadge
    let detail: String?
    let isPreview: Bool

    init(
        id: UUID = UUID(),
        itemID: UUID = UUID(),
        chatID: UUID? = nil,
        title: String,
        place: String? = nil,
        fromStatus: DeskStatusBadge?,
        toStatus: DeskStatusBadge,
        detail: String? = nil,
        isPreview: Bool = false
    ) {
        self.id = id
        self.itemID = itemID
        self.chatID = chatID
        self.title = title
        self.place = place
        self.fromStatus = fromStatus
        self.toStatus = toStatus
        self.detail = detail
        self.isPreview = isPreview
    }

    var isStatusMove: Bool {
        fromStatus != nil && fromStatus != toStatus
    }
}

/// Compares consecutive `Companion.Desk` snapshots to detect meaningful status moves,
/// newly added tasks, and in-place task updates (ignoring live streaming noise).
enum DeskUpdateDetector {
    private struct TrackedItem: Equatable {
        let key: UUID
        let chatID: UUID?
        let title: String
        let place: String?
        let status: DeskStatusBadge
        let fingerprint: String
        let detail: String?
    }

    /// Returns prioritized update events (status moves first, then new items, then meaningful updates).
    static func diff(from previous: Companion.Desk, to current: Companion.Desk) -> [DeskUpdateEvent] {
        let oldMap = index(previous)
        let newMap = index(current)

        var moves: [DeskUpdateEvent] = []
        var additions: [DeskUpdateEvent] = []
        var updates: [DeskUpdateEvent] = []

        for (key, now) in newMap {
            if let before = oldMap[key] {
                if before.status != now.status {
                    moves.append(DeskUpdateEvent(
                        itemID: key,
                        chatID: now.chatID,
                        title: now.title,
                        place: now.place,
                        fromStatus: before.status,
                        toStatus: now.status,
                        detail: now.detail
                    ))
                } else if before.fingerprint != now.fingerprint {
                    updates.append(DeskUpdateEvent(
                        itemID: key,
                        chatID: now.chatID,
                        title: now.title,
                        place: now.place,
                        fromStatus: before.status,
                        toStatus: now.status,
                        detail: now.detail ?? "Task updated"
                    ))
                }
            } else {
                additions.append(DeskUpdateEvent(
                    itemID: key,
                    chatID: now.chatID,
                    title: now.title,
                    place: now.place,
                    fromStatus: nil,
                    toStatus: now.status,
                    detail: now.detail
                ))
            }
        }

        // Order deterministically: status moves first (most important), then new tasks, then updates.
        let ordered = moves.sorted { $0.title < $1.title }
            + additions.sorted { $0.title < $1.title }
            + updates.sorted { $0.title < $1.title }
        return Array(ordered.prefix(3))
    }

    private static func cleanDetail(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let flat = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !flat.isEmpty else { return nil }
        return flat.count > 84 ? String(flat.prefix(83)).trimmingCharacters(in: .whitespaces) + "\u{2026}" : flat
    }

    private static func index(_ desk: Companion.Desk) -> [UUID: TrackedItem] {
        var map: [UUID: TrackedItem] = [:]

        // Insert lowest-priority buckets first so higher-priority live states (Needs you / Working) win.
        for item in desk.done ?? [] {
            let key = item.task ?? item.id
            let title = item.taskText ?? item.title
            map[key] = TrackedItem(
                key: key,
                chatID: item.id,
                title: title,
                place: item.place,
                status: .done,
                fingerprint: "done|\(title)|\(item.goal ?? "")",
                detail: nil
            )
        }

        for item in desk.onHold ?? [] {
            let key = item.id
            let fp = "hold|\(item.text)|\(item.reason ?? "")|\(item.note ?? "")|\(item.goal ?? "")|\(item.lastUpdatedByAgentAt?.timeIntervalSince1970 ?? 0)|\(item.lastAgentNote ?? "")|\(item.suggestedDoneReason ?? "")"
            map[key] = TrackedItem(
                key: key,
                chatID: item.chatID,
                title: item.text,
                place: item.place,
                status: .waiting,
                fingerprint: fp,
                detail: cleanDetail(item.lastAgentNote ?? item.suggestedDoneReason ?? (item.isWaitingForResponse ? "Waiting for response" : item.note))
            )
        }

        for item in desk.ready ?? [] {
            let key = item.task ?? item.id
            let title = item.taskText ?? item.title
            let fp = "ready|\(title)|\(item.goal ?? "")|\(item.lastUpdatedByAgentAt?.timeIntervalSince1970 ?? 0)|\(item.lastAgentNote ?? "")|\(item.suggestedDoneReason ?? "")"
            map[key] = TrackedItem(
                key: key,
                chatID: item.id,
                title: title,
                place: item.place,
                status: .ready,
                fingerprint: fp,
                detail: cleanDetail(item.lastAgentNote ?? item.suggestedDoneReason ?? item.text)
            )
        }

        for item in desk.incoming {
            let key = item.id
            let fp = "todo|\(item.text)|\(item.note ?? "")|\(item.goal ?? "")|\(item.proposed?.name ?? "")|\(item.lastUpdatedByAgentAt?.timeIntervalSince1970 ?? 0)|\(item.lastAgentNote ?? "")|\(item.suggestedDoneReason ?? "")"
            map[key] = TrackedItem(
                key: key,
                chatID: nil,
                title: item.text,
                place: item.proposed?.name,
                status: .todo,
                fingerprint: fp,
                detail: cleanDetail(item.lastAgentNote ?? item.suggestedDoneReason ?? item.note)
            )
        }

        for item in desk.working {
            let key = item.task ?? item.id
            let title = item.taskText ?? item.title
            // Intentionally omit `item.activity` from fingerprint so live streaming steps don't spam tooltips.
            let fp = "working|\(title)|\(item.goal ?? "")|\(item.lastUpdatedByAgentAt?.timeIntervalSince1970 ?? 0)|\(item.lastAgentNote ?? "")|\(item.suggestedDoneReason ?? "")"
            map[key] = TrackedItem(
                key: key,
                chatID: item.id,
                title: title,
                place: item.place,
                status: .working,
                fingerprint: fp,
                detail: cleanDetail(item.lastAgentNote ?? item.suggestedDoneReason)
            )
        }

        for item in desk.needsYou {
            let key = item.task ?? item.chatID
            let title = item.taskText ?? item.title
            let fp = "needs|\(title)|\(item.kind)|\(item.text)"
            map[key] = TrackedItem(
                key: key,
                chatID: item.chatID,
                title: title,
                place: item.place,
                status: .needsYou,
                fingerprint: fp,
                detail: cleanDetail(item.text)
            )
        }

        return map
    }
}

// MARK: - Speech-Bubble Shape

/// A unified speech-bubble popover shape with a soft top caret pointing directly up at the Desk icon.
private struct DeskTooltipBubbleShape: Shape {
    var caretX: CGFloat
    var cornerRadius: CGFloat = 12
    var caretWidth: CGFloat = 14
    var caretHeight: CGFloat = 7

    func path(in rect: CGRect) -> Path {
        let r = cornerRadius
        let top = rect.minY + caretHeight
        let bottom = rect.maxY
        let left = rect.minX
        let right = rect.maxX
        let halfW = caretWidth / 2
        let cx = min(max(caretX, left + r + halfW + 2), right - r - halfW - 2)

        var p = Path()
        p.move(to: CGPoint(x: left + r, y: top))
        // Leading edge to caret
        p.addLine(to: CGPoint(x: cx - halfW, y: top))
        // Soft-tipped upward caret
        p.addQuadCurve(to: CGPoint(x: cx, y: rect.minY), control: CGPoint(x: cx - halfW * 0.35, y: top))
        p.addQuadCurve(to: CGPoint(x: cx + halfW, y: top), control: CGPoint(x: cx + halfW * 0.35, y: top))
        // Top-right corner
        p.addLine(to: CGPoint(x: right - r, y: top))
        p.addArc(center: CGPoint(x: right - r, y: top + r), radius: r, startAngle: .degrees(-90), endAngle: .degrees(0), clockwise: false)
        // Bottom-right corner
        p.addLine(to: CGPoint(x: right, y: bottom - r))
        p.addArc(center: CGPoint(x: right - r, y: bottom - r), radius: r, startAngle: .degrees(0), endAngle: .degrees(90), clockwise: false)
        // Bottom-left corner
        p.addLine(to: CGPoint(x: left + r, y: bottom))
        p.addArc(center: CGPoint(x: left + r, y: bottom - r), radius: r, startAngle: .degrees(90), endAngle: .degrees(180), clockwise: false)
        // Top-left corner
        p.addLine(to: CGPoint(x: left, y: top + r))
        p.addArc(center: CGPoint(x: left + r, y: top + r), radius: r, startAngle: .degrees(180), endAngle: .degrees(270), clockwise: false)
        p.closeSubpath()
        return p
    }
}

// MARK: - Animated SwiftUI View

struct DeskUpdateTooltipView: View {
    let event: DeskUpdateEvent
    let caretX: CGFloat
    let cardWidth: CGFloat
    let onOpen: () -> Void
    let onDismiss: () -> Void
    let onHoverChange: (Bool) -> Void

    @State private var appeared = false
    @State private var morphed = false
    @State private var pulseRing = false
    @State private var hovering = false
    @Environment(\.colorScheme) private var colorScheme

    private var activeColor: Color {
        if morphed { return event.toStatus.color }
        return event.fromStatus?.color ?? event.toStatus.color
    }

    private var caretFraction: CGFloat {
        guard cardWidth > 0 else { return 0.5 }
        return min(max(caretX / cardWidth, 0.1), 0.9)
    }

    private var actionKindLabel: String {
        if event.isStatusMove { return "Moved" }
        if event.fromStatus == nil { return "New" }
        return "Updated"
    }

    private var headerRow: some View {
        HStack(spacing: 6) {
            ZStack {
                Circle()
                    .fill(activeColor.opacity(0.2))
                    .frame(width: 18, height: 18)
                Image(systemName: "lamp.desk.fill")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(activeColor)
            }
            Text("Desk")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
            if let place = event.place, !place.isEmpty {
                Text("\u{00B7}")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                Text(place)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            if hovering {
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 18, height: 18)
                        .background(Circle().fill(Color.primary.opacity(0.08)))
                }
                .buttonStyle(.plain)
                .transition(.opacity)
            } else {
                Text(actionKindLabel)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.tertiary)
            }
        }
    }

    var body: some View {
        let bubble = DeskTooltipBubbleShape(caretX: caretX)
        VStack(alignment: .leading, spacing: 8) {
            headerRow

            // Task title
            Text(event.title)
                .font(.callout.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)

            // Animated status transition track
            statusTransitionTrack

            // Optional detail note
            if let detail = event.detail, !detail.isEmpty {
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .opacity(morphed ? 1 : 0.45)
            }
        }
        .padding(.horizontal, 13)
        .padding(.top, 18) // Includes 7pt caret height + 11pt top inset
        .padding(.bottom, 12)
        .frame(width: cardWidth, alignment: .leading)
        .background {
            bubble
                .fill(.regularMaterial)
                .overlay(
                    bubble.fill(activeColor.opacity(colorScheme == .dark ? 0.06 : 0.04))
                )
        }
        .overlay {
            bubble
                .stroke(
                    LinearGradient(
                        colors: [activeColor.opacity(morphed ? 0.45 : 0.22), Color.primary.opacity(0.14)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 1
                )
        }
        .shadow(color: .black.opacity(colorScheme == .dark ? 0.42 : 0.16), radius: 14, y: 6)
        .contentShape(bubble)
        .onTapGesture { onOpen() }
        .onHover { isOver in
            withAnimation(.easeInOut(duration: 0.14)) { hovering = isOver }
            onHoverChange(isOver)
        }
        .scaleEffect(appeared ? 1 : 0.86, anchor: UnitPoint(x: caretFraction, y: 0))
        .offset(y: appeared ? 0 : -8)
        .opacity(appeared ? 1 : 0)
        .padding(16) // Breathing room for drop shadow inside the transparent NSPanel
        .task(id: event.id) {
            appeared = false
            morphed = false
            pulseRing = false
            withAnimation(.spring(response: 0.34, dampingFraction: 0.78)) {
                appeared = true
            }
            try? await Task.sleep(for: .milliseconds(540))
            guard !Task.isCancelled else { return }
            withAnimation(.spring(response: 0.46, dampingFraction: 0.76)) {
                morphed = true
            }
            withAnimation(.easeOut(duration: 0.65)) {
                pulseRing = true
            }
        }
    }

    private static let statusPillWidth: CGFloat = 114

    @ViewBuilder
    private var statusTransitionTrack: some View {
        HStack(spacing: 8) {
            if let from = event.fromStatus, from != event.toStatus {
                // Moving from old status -> new status
                statusPill(from, muted: morphed, struck: morphed)
                if morphed {
                    Image(systemName: "arrow.right")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(event.toStatus.color.opacity(0.85))
                        .transition(.asymmetric(
                            insertion: .move(edge: .leading).combined(with: .opacity),
                            removal: .opacity
                        ))
                    statusPill(event.toStatus, muted: false, struck: false, highlight: true)
                        .transition(.asymmetric(
                            insertion: .scale(scale: 0.75).combined(with: .move(edge: .leading)).combined(with: .opacity),
                            removal: .opacity
                        ))
                }
            } else if event.fromStatus == nil {
                // Newly added task
                if !morphed {
                    HStack(spacing: 4.5) {
                        Image(systemName: "plus.circle.fill")
                            .font(.system(size: 10.5, weight: .semibold))
                        Text("Added")
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(.secondary)
                    .frame(width: Self.statusPillWidth)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(Color.primary.opacity(0.08)))
                    .transition(.opacity)
                } else {
                    HStack(spacing: 4.5) {
                        Image(systemName: "plus.circle.fill")
                            .font(.system(size: 10, weight: .semibold))
                        Text("Added")
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(.secondary)
                    .frame(width: Self.statusPillWidth)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(Color.primary.opacity(0.06)))
                    .opacity(0.7)
                    .transition(.opacity)
                    Image(systemName: "arrow.right")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(event.toStatus.color.opacity(0.85))
                        .transition(.move(edge: .leading).combined(with: .opacity))
                    statusPill(event.toStatus, muted: false, struck: false, highlight: true)
                        .transition(.scale(scale: 0.75).combined(with: .opacity))
                }
            } else {
                // Updated in place
                statusPill(event.toStatus, muted: false, struck: false, highlight: morphed)
                if morphed {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.system(size: 9.5, weight: .semibold))
                        Text("Updated")
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(event.toStatus.color)
                    .frame(width: Self.statusPillWidth)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(event.toStatus.color.opacity(0.10)))
                    .transition(.move(edge: .leading).combined(with: .opacity))
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .center)
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                .fill(Color.primary.opacity(colorScheme == .dark ? 0.06 : 0.045))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                .strokeBorder(activeColor.opacity(morphed ? 0.34 : 0.12), lineWidth: 1)
        )
    }

    private func statusPill(_ status: DeskStatusBadge, muted: Bool, struck: Bool, highlight: Bool = false) -> some View {
        HStack(spacing: 4.5) {
            Image(systemName: status.symbol)
                .font(.system(size: 10.5, weight: .semibold))
                .symbolEffect(.bounce, value: highlight && morphed)
            Text(status.pillLabel)
                .font(.caption.weight(.semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.82)
                .strikethrough(struck, color: .secondary.opacity(0.7))
        }
        .foregroundStyle(muted ? AnyShapeStyle(.secondary) : AnyShapeStyle(status.color))
        .padding(.horizontal, 8)
        .frame(width: Self.statusPillWidth)
        .padding(.vertical, 4)
        .background(
            Capsule()
                .fill(muted ? Color.primary.opacity(0.06) : status.color.opacity(0.16))
        )
        .overlay {
            if highlight {
                Capsule()
                    .strokeBorder(status.color.opacity(pulseRing ? 0.0 : 0.75), lineWidth: pulseRing ? 0.5 : 2)
                    .scaleEffect(pulseRing ? 1.18 : 1.0)
            }
        }
        .opacity(muted ? 0.65 : 1.0)
    }
}

// MARK: - Non-Activating AppKit Child Panel Controller

/// Presents animated `DeskUpdateTooltipView` cards directly underneath the toolbar's Desk icon
/// in a borderless, non-activating child panel so typing focus is never stolen.
@MainActor
final class DeskUpdateTooltipController {
    private var panel: NSPanel?
    private weak var parentWindow: NSWindow?
    private var queue: [DeskUpdateEvent] = []
    private var current: DeskUpdateEvent?
    private var dismissTask: Task<Void, Never>?
    private var hovering = false
    private var anchorProvider: (() -> NSRect?)?
    private var onOpenHandler: ((DeskUpdateEvent) -> Void)?
    private var onStatusColorChange: ((NSColor?) -> Void)?

    private let cardWidth: CGFloat = 304
    private let shadowPad: CGFloat = 16

    func enqueue(
        _ event: DeskUpdateEvent,
        in window: NSWindow,
        anchor: @escaping () -> NSRect?,
        onOpen: @escaping (DeskUpdateEvent) -> Void,
        onStatusColorChange: @escaping (NSColor?) -> Void
    ) {
        parentWindow = window
        anchorProvider = anchor
        onOpenHandler = onOpen
        self.onStatusColorChange = onStatusColorChange

        // Deduplicate identical consecutive events
        if current?.itemID == event.itemID && current?.toStatus == event.toStatus && current?.fromStatus == event.fromStatus && !event.isPreview {
            return
        }
        if queue.count >= 3 {
            queue.removeFirst()
        }
        queue.append(event)

        if current == nil {
            showNext()
        } else {
            // Shorten remaining hold time slightly when another update is waiting
            rescheduleDismiss(after: .milliseconds(2600))
        }
    }

    var isShowingPreview: Bool {
        current?.isPreview == true || queue.contains(where: \.isPreview)
    }

    func dismissImmediately() {
        dismissTask?.cancel()
        dismissTask = nil
        queue.removeAll()
        current = nil
        hovering = false
        onStatusColorChange?(nil)
        tearDownPanel()
    }

    private func showNext() {
        guard !queue.isEmpty, let window = parentWindow, window.isVisible else {
            current = nil
            onStatusColorChange?(nil)
            tearDownPanel()
            return
        }
        let event = queue.removeFirst()
        current = event
        hovering = false
        present(event, in: window)

        // Briefly highlight the Desk lamp icon in the new status color as the morph completes
        onStatusColorChange?(event.toStatus.nsColor)
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(1600))
            guard let self, self.current?.id == event.id else { return }
            self.onStatusColorChange?(nil)
        }

        rescheduleDismiss(after: queue.isEmpty ? .milliseconds(4400) : .milliseconds(2900))
    }

    private func present(_ event: DeskUpdateEvent, in window: NSWindow) {
        let anchorRect = anchorProvider?() ?? NSRect(
            x: window.frame.minX + 340,
            y: window.frame.maxY - 38,
            width: 34,
            height: 24
        )

        let minCardX = window.frame.minX + 12
        let maxCardX = max(minCardX, window.frame.maxX - 12 - cardWidth)
        let cardX = min(max(anchorRect.midX - cardWidth / 2, minCardX), maxCardX)
        let caretX = anchorRect.midX - cardX

        let rootView = DeskUpdateTooltipView(
            event: event,
            caretX: caretX,
            cardWidth: cardWidth,
            onOpen: { [weak self] in
                guard let self else { return }
                let opened = event
                self.dismissImmediately()
                self.onOpenHandler?(opened)
            },
            onDismiss: { [weak self] in
                self?.advanceOrClose()
            },
            onHoverChange: { [weak self] over in
                guard let self else { return }
                self.hovering = over
                if over {
                    self.dismissTask?.cancel()
                    self.dismissTask = nil
                } else {
                    self.rescheduleDismiss(after: .milliseconds(1800))
                }
            }
        )

        let host = NSHostingView(rootView: rootView)
        host.translatesAutoresizingMaskIntoConstraints = false
        let fitting = host.fittingSize
        let panelWidth = cardWidth + shadowPad * 2
        let panelHeight = max(124, fitting.height)
        // Align the caret tip (inside top shadowPad) right beneath the Desk icon's bottom edge
        let panelOrigin = NSPoint(
            x: cardX - shadowPad,
            y: anchorRect.minY - panelHeight + shadowPad + 3
        )
        let frame = NSRect(origin: panelOrigin, size: NSSize(width: panelWidth, height: panelHeight))

        let p: NSPanel
        if let existing = panel {
            p = existing
            p.contentView = host
            p.setFrame(frame, display: true)
        } else {
            p = NSPanel(
                contentRect: frame,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = false
            p.level = .floating
            p.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
            p.hidesOnDeactivate = false
            p.isReleasedWhenClosed = false
            p.contentView = host
            panel = p
        }

        if p.parent !== window {
            p.parent?.removeChildWindow(p)
            window.addChildWindow(p, ordered: .above)
        }
        p.alphaValue = 1
        p.orderFront(nil)
    }

    private func rescheduleDismiss(after delay: Duration) {
        dismissTask?.cancel()
        dismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled, !self.hovering else { return }
            self.advanceOrClose()
        }
    }

    private func advanceOrClose() {
        dismissTask?.cancel()
        dismissTask = nil
        if !queue.isEmpty {
            showNext()
            return
        }
        guard let p = panel else {
            current = nil
            onStatusColorChange?(nil)
            return
        }
        let closingID = current?.id
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.22
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            p.animator().alphaValue = 0
            var lifted = p.frame
            lifted.origin.y += 6
            p.animator().setFrame(lifted, display: true)
        }, completionHandler: { [weak self] in
            Task { @MainActor in
                guard let self, self.current?.id == closingID else { return }
                self.current = nil
                self.onStatusColorChange?(nil)
                self.tearDownPanel()
            }
        })
    }

    private func tearDownPanel() {
        guard let p = panel else { return }
        p.parent?.removeChildWindow(p)
        p.orderOut(nil)
        panel = nil
    }
}
