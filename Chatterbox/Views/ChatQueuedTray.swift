import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct QueuedMessagesTray: View {
    let items: [DisplayItem]
    let isRunning: Bool
    let autoResume: Bool
    let autoResumePausedReason: String?
    let accent: Color
    var sendColor: Color? = nil
    let maxHeight: CGFloat
    let onToggleAutoResume: (Bool) -> Void
    let onSelectAllAutoSend: (Bool) -> Void
    let onReorder: ([UUID]) -> Void
    let onSend: (UUID) -> Void
    let onSendNext: (UUID) -> Void
    let onSendAll: () -> Void
    let onEdit: (DisplayItem) -> Void
    let onRemove: (UUID) -> Void
    let onClearAll: () -> Void
    var embedded: Bool = false
    var latestEnqueue: QueueEnqueueEvent? = nil

    @State var expanded = false
    @State private var confirmingClearAll = false
    @State private var headerHeight: CGFloat = 48
    @State private var contentHeight: CGFloat = 0
    @State private var draggingID: UUID?
    @State private var trayPulse = false
    @State private var peeking = false
    @State private var flashText: String?
    @State private var shimmerID: UUID?
    @State private var highlightedItemID: UUID?
    @State private var lastHandledEventID: UUID?
    @State private var animationTask: Task<Void, Never>?

    private var sendLabel: String { isRunning ? "Send Now" : "Send" }
    private var resolvedSendColor: Color { sendColor ?? accent }
    private var armedItem: DisplayItem? { items.first { $0.sendNext == true } }
    private var selectedCount: Int { items.filter { $0.sendNext == true }.count }
    private var allSelected: Bool { !items.isEmpty && selectedCount == items.count }
    private var isPaused: Bool { autoResume && autoResumePausedReason != nil }
    private var isSingle: Bool { items.count == 1 }
    private var maxBodyHeight: CGFloat { max(60, maxHeight - (isSingle ? 0 : headerHeight) - 2) }

    var body: some View {
        VStack(alignment: .trailing, spacing: 8) {
            collapsibleCard
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.top, embedded ? 0 : 6)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("queued-messages-tray")
        .onAppear { handleEnqueue(latestEnqueue) }
        .onChange(of: latestEnqueue?.id) { _, _ in handleEnqueue(latestEnqueue) }
        .onDisappear { animationTask?.cancel() }
        .confirmationDialog(
            "Clear all \(items.count) queued messages?",
            isPresented: $confirmingClearAll,
            titleVisibility: .visible
        ) {
            Button("Clear All", role: .destructive) { onClearAll() }
            Button("Cancel", role: .cancel) {}
        }
    }

    private func handleEnqueue(_ event: QueueEnqueueEvent?) {
        guard let event, event.id != lastHandledEventID else { return }
        lastHandledEventID = event.id
        guard event.style != .none else { return }
        animationTask?.cancel()
        let impactDelay: UInt64 = (event.style == .ghostLift || event.style == .ticketStub) ? 150 : 0
        animationTask = Task { @MainActor in
            if impactDelay > 0 {
                try? await Task.sleep(for: .milliseconds(impactDelay))
                guard !Task.isCancelled else { return }
            }
            withAnimation(.spring(response: 0.28, dampingFraction: 0.74)) {
                trayPulse = true
                flashText = event.style.flashText(for: event.queueNumber)
                highlightedItemID = items.last?.id
                if event.style == .peekAndTuck, !expanded, !isSingle {
                    peeking = true
                }
            }
            if event.style == .shimmerCheck {
                shimmerID = event.id
            }
            try? await Task.sleep(for: .milliseconds(320))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.24)) {
                trayPulse = false
            }
            try? await Task.sleep(for: .milliseconds(560))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.35)) {
                highlightedItemID = nil
            }
            try? await Task.sleep(for: .milliseconds(420))
            guard !Task.isCancelled else { return }
            withAnimation(.snappy(duration: 0.22)) {
                flashText = nil
                peeking = false
            }
        }
    }

    private func moveItem(at index: Int, by delta: Int) {
        let target = index + delta
        guard target >= 0, target < items.count else { return }
        var ids = items.map(\.id)
        let moved = ids.remove(at: index)
        ids.insert(moved, at: target)
        withAnimation(.snappy(duration: 0.18)) {
            onReorder(ids)
        }
    }

    private var autoResumeToggleButton: some View {
        QueuedActionIconButton(
            systemImage: isPaused ? "pause.fill" : "repeat",
            glyphSize: 12,
            label: autoResume ? (isPaused ? "Auto-resume paused" : "Auto-resume on") : "Auto-resume off",
            help: autoResume
                ? (isPaused
                   ? "Auto-resume paused (\(autoResumePausedReason ?? "needs input")). Click to turn off."
                   : "Auto-resume on: sends selected queued prompts one by one when each turn finishes (pauses if a reply needs you). Click to turn off.")
                : "Turn on Auto-resume to send selected queued prompts automatically after each turn (unless a reply needs you)",
            style: autoResume ? .filled(isPaused ? Color.attention : accent) : .neutral(emphasized: true),
            identifier: "queued-auto-resume-toggle"
        ) {
            let next = !autoResume
            onToggleAutoResume(next)
            if next && items.count > 1 && !expanded {
                withAnimation(.snappy(duration: 0.2)) { expanded = true }
            }
        }
    }

    private var sendAllIconButton: some View {
        QueuedDoubleArrowIconButton(
            label: isRunning ? "Send All Now" : "Send All",
            help: isRunning ? "Stop the current turn and send all queued messages together" : "Send all queued messages together",
            style: expanded && !autoResume ? .filled(accent) : .neutral(emphasized: true),
            identifier: "queued-send-all",
            action: onSendAll
        )
    }

    @ViewBuilder
    private func removeButton(for item: DisplayItem) -> some View {
        QueuedActionIconButton(
            systemImage: "trash",
            glyphSize: 11.5,
            label: "Remove from queue",
            help: "Remove from queue",
            style: .hoverTinted(.red),
            identifier: "queued-remove"
        ) {
            onRemove(item.id)
        }
    }

    @ViewBuilder
    private func rowActionButtons(for item: DisplayItem) -> some View {
        let isNext = isRunning && item.sendNext == true
        HStack(spacing: 6) {
            QueuedActionIconButton(
                systemImage: "pencil",
                label: "Edit",
                help: "Move back to message box",
                style: .neutral(emphasized: false),
                identifier: "queued-edit"
            ) {
                onEdit(item)
            }
            if isRunning && !autoResume {
                QueuedActionIconButton(
                    systemImage: "arrow.turn.down.right",
                    label: isNext ? "Sending Next" : "Send Next",
                    help: isNext
                        ? "Will auto-send as soon as this turn finishes (click to cancel)"
                        : "Auto-send right after the current turn finishes",
                    // Off: white like the other buttons (Shelby, 2026-12-08); on: the queued color.
                    style: isNext ? .filled(accent) : .neutral(emphasized: true),
                    identifier: "queued-send-next"
                ) {
                    onSendNext(item.id)
                }
            }
            QueuedActionIconButton(
                systemImage: "arrow.up",
                label: sendLabel,
                help: isRunning ? "Stop the current turn and send immediately" : "Send message",
                style: .filled(resolvedSendColor),
                identifier: "queued-send-now"
            ) {
                onSend(item.id)
            }
        }
    }

    @ViewBuilder
    private func reorderStepper(at index: Int) -> some View {
        VStack(spacing: 0) {
            Button { moveItem(at: index, by: -1) } label: {
                Image(systemName: "chevron.up")
                    .font(.system(size: 9.5, weight: .bold))
                    .frame(width: 18, height: 13)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(index == 0 ? .quaternary : .secondary)
            .disabled(index == 0)
            .help("Move up in queue")
            .accessibilityLabel("Move up")
            .accessibilityIdentifier("queued-move-up")

            Button { moveItem(at: index, by: 1) } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 9.5, weight: .bold))
                    .frame(width: 18, height: 13)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(index + 1 >= items.count ? .quaternary : .secondary)
            .disabled(index + 1 >= items.count)
            .help("Move down in queue")
            .accessibilityLabel("Move down")
            .accessibilityIdentifier("queued-move-down")
        }
    }

    private var collapsibleCard: some View {
        let isNextArmed = (isRunning || autoResume) && armedItem != nil
        let singleItem = isSingle ? items.first : nil
        let headerTitle: String = {
            if isPaused { return "Paused" }
            if autoResume { return "\(selectedCount)/\(items.count) queued" }
            return "\(items.count) queued"
        }()
        return VStack(alignment: .leading, spacing: 0) {
            if let singleItem {
                // One queued prompt: show it directly with no "1 queued" header (Shelby, 2026-12-08).
                ScrollView {
                    expandedBody(singleItem: singleItem)
                        .background {
                            GeometryReader { geo in
                                Color.clear
                                    .onAppear { contentHeight = geo.size.height }
                                    .onChange(of: geo.size.height) { _, h in contentHeight = h }
                            }
                        }
                }
                .frame(height: contentHeight > 0 ? min(contentHeight, maxBodyHeight) : min(60, maxBodyHeight))
            } else {
                // Header bar for 2+ queued prompts: Auto-resume far left, count, Send All + chevron on right;
                // clicking anywhere on the header bar toggles expand/collapse (Shelby, 2026-12-08).
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 8) {
                        autoResumeToggleButton

                        Text(headerTitle)
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(isPaused ? Color.attention : (autoResume ? accent : .primary))
                            .lineLimit(1)
                            .contentTransition(.numericText())
                            .allowsHitTesting(false)

                        if let flashText {
                            Text(flashText)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(accent)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(accent.opacity(0.16)))
                                .transition(.opacity.combined(with: .move(edge: .leading)))
                                .allowsHitTesting(false)
                        }

                        Spacer(minLength: 4)

                        sendAllIconButton

                        Image(systemName: expanded ? "chevron.up" : "chevron.down")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 22, height: 24)
                            .allowsHitTesting(false)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)

                    if !expanded, let reason = autoResumePausedReason, autoResume {
                        Text(reason)
                            .font(.caption)
                            .foregroundStyle(Color.attention)
                            .lineLimit(1)
                            .padding(.horizontal, 12)
                            .padding(.bottom, 8)
                            .allowsHitTesting(false)
                    }
                }
                .background {
                    Button {
                        withAnimation(.snappy(duration: 0.2)) { expanded.toggle() }
                    } label: {
                        Color.clear.contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(expanded ? "Minimize queued messages" : "Expand queued messages")
                    .accessibilityLabel(expanded ? "Minimize queued messages" : "Expand queued messages")
                    .accessibilityIdentifier("queued-toggle")
                    // Clearing them all: right-click the header, out of the header's buttons (Shelby, 2026-12-08).
                    .contextMenu {
                        Button("Clear All \(items.count) Queued…", role: .destructive) {
                            confirmingClearAll = true
                        }
                    }
                }
                .background {
                    GeometryReader { geo in
                        Color.clear
                            .onAppear { headerHeight = geo.size.height }
                            .onChange(of: geo.size.height) { _, h in headerHeight = h }
                    }
                }

                if expanded {
                    Divider().opacity(0.5)
                    ScrollView {
                        expandedBody(singleItem: nil)
                            .background {
                                GeometryReader { geo in
                                    Color.clear
                                        .onAppear { contentHeight = geo.size.height }
                                        .onChange(of: geo.size.height) { _, h in contentHeight = h }
                                }
                            }
                    }
                    .frame(height: contentHeight > 0 ? min(contentHeight, maxBodyHeight) : min(60, maxBodyHeight))
                } else if peeking, let newest = items.last {
                    Divider().opacity(0.45)
                    HStack(spacing: 8) {
                        Text("\(items.count)")
                            .font(.caption2.weight(.bold).monospacedDigit())
                            .foregroundStyle(.white)
                            .frame(width: 18, height: 18)
                            .background(Circle().fill(accent))
                        Text(newest.text.isEmpty ? "Attachment" : newest.text)
                            .font(.callout)
                            .lineLimit(2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(accent.opacity(0.14))
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
        }
        .overlay(QueueShimmerOverlay(triggerID: shimmerID, accent: accent))
        .background {
            if embedded {
                (isPaused ? Color.attention : accent).opacity(trayPulse ? 0.19 : ((isSingle && isNextArmed) || autoResume ? 0.12 : 0.07))
            } else {
                ZStack {
                    if !expanded && !isSingle {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(accent.opacity(0.05))
                            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(accent.opacity(0.22), lineWidth: 1))
                            .padding(.horizontal, 6)
                            .offset(y: 4)
                    }
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(Color(nsColor: .controlBackgroundColor))
                        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).fill((isPaused ? Color.attention : accent).opacity((isSingle && isNextArmed) || autoResume ? 0.11 : 0.07)))
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .strokeBorder(
                                    (isPaused ? Color.attention : accent).opacity((isSingle && isNextArmed) || autoResume ? 0.55 : 0.32),
                                    style: (isSingle && !isNextArmed && !autoResume)
                                        ? StrokeStyle(lineWidth: 1, dash: [4, 3])
                                        : StrokeStyle(lineWidth: (isSingle && isNextArmed) || autoResume ? 1.25 : 1)
                                )
                        )
                }
            }
        }
        .padding(.bottom, (embedded || expanded || isSingle) ? 0 : 4)
    }

    @ViewBuilder
    private func expandedBody(singleItem: DisplayItem?) -> some View {
        if let singleItem {
            VStack(alignment: .leading, spacing: 8) {
                if autoResume {
                    autoResumeSubbar(singleItem: singleItem)
                }
                HStack(alignment: .top, spacing: 10) {
                    removeButton(for: singleItem)
                    VStack(alignment: .leading, spacing: 6) {
                        if !singleItem.text.isEmpty {
                            Text(singleItem.text)
                                .font(.callout)
                                .foregroundStyle(autoResume && singleItem.sendNext != true ? .secondary : .primary)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.top, 5)
                        }
                        if let files = singleItem.attachments, !files.isEmpty {
                            QueuedThumbnails(attachments: files)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    rowActionButtons(for: singleItem)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, embedded ? 9 : 12)
            .background(highlightedItemID == singleItem.id ? accent.opacity(0.18) : Color.clear)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                if autoResume {
                    autoResumeSubbar(singleItem: nil)
                    Divider().opacity(0.35)
                }
                ForEach(Array(items.enumerated()), id: \.element.id) { idx, item in
                    let isSelected = item.sendNext == true
                    let isNext = isRunning && isSelected
                    HStack(alignment: .top, spacing: 8) {
                        removeButton(for: item)
                        HStack(spacing: 8) {
                            reorderStepper(at: idx)
                            if autoResume {
                                Button { onSendNext(item.id) } label: {
                                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                        .font(.system(size: 16, weight: .semibold))
                                        .foregroundStyle(isSelected ? accent : .secondary)
                                        .frame(width: 20, height: 20)
                                        .contentShape(Circle())
                                }
                                .buttonStyle(.plain)
                                .help(isSelected ? "Included in Auto-resume (click to skip)" : "Click to include in Auto-resume")
                                .accessibilityLabel(isSelected ? "Selected for Auto-resume" : "Not selected for Auto-resume")
                                .accessibilityIdentifier("queued-auto-checkbox")
                            } else {
                                Text("\(idx + 1)")
                                    .font(.caption2.weight(.bold).monospacedDigit())
                                    .foregroundStyle(isNext ? .white : .secondary)
                                    .frame(width: 18, height: 18)
                                    .background(Circle().fill(isNext ? accent : Color.primary.opacity(0.08)))
                            }
                        }
                        .frame(height: 26)
                        VStack(alignment: .leading, spacing: 6) {
                            if !item.text.isEmpty {
                                Text(item.text)
                                    .font(.callout)
                                    .foregroundStyle(autoResume && !isSelected ? .secondary : .primary)
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .padding(.top, 5)
                            }
                            if let files = item.attachments, !files.isEmpty {
                                QueuedThumbnails(attachments: files)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        rowActionButtons(for: item)
                    }
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(highlightedItemID == item.id ? accent.opacity(0.18) : Color.clear)
                    )
                    .padding(.vertical, 2)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(draggingID == item.id ? accent.opacity(0.10) : Color.clear)
                    )
                    .onDrag {
                        draggingID = item.id
                        return NSItemProvider(object: item.id.uuidString as NSString)
                    }
                    .onDrop(of: [.plainText], delegate: QueuedReorderDropDelegate(
                        targetID: item.id,
                        itemIDs: items.map(\.id),
                        draggingID: $draggingID,
                        onReorder: onReorder
                    ))
                    if idx + 1 < items.count { Divider().opacity(0.35) }
                }
            }
            .padding(12)
        }
    }

    @ViewBuilder
    private func autoResumeSubbar(singleItem: DisplayItem?) -> some View {
        HStack(spacing: 8) {
            if let reason = autoResumePausedReason {
                Label("\(reason) — reply to continue", systemImage: "pause.circle.fill")
                    .font(.caption)
                    .foregroundStyle(Color.attention)
            } else if let singleItem {
                Button { onSendNext(singleItem.id) } label: {
                    HStack(spacing: 6) {
                        Image(systemName: singleItem.sendNext == true ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(singleItem.sendNext == true ? accent : .secondary)
                        Text(singleItem.sendNext == true
                             ? "Will auto-send when turn finishes (unless reply needs you)"
                             : "Skipped — click to include in Auto-resume")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("queued-auto-checkbox")
            } else {
                Text("Checked prompts send one by one · pauses if a reply needs you · drag to reorder")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            if singleItem != nil {
                Button("Turn off") { onToggleAutoResume(false) }
                    .buttonStyle(.plain)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(accent)
            } else {
                if !isRunning, let firstSelected = armedItem {
                    Button("Start") { onSend(firstSelected.id) }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.mini)
                        .tint(accent)
                }
                Button(allSelected ? "Select None" : "Select All") {
                    onSelectAllAutoSend(!allSelected)
                }
                .buttonStyle(.plain)
                .font(.caption.weight(.medium))
                .foregroundStyle(accent)
                .accessibilityIdentifier("queued-auto-select-all")
            }
        }
    }

    private func previewText(for item: DisplayItem) -> String {
        let trimmed = item.text.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\n", with: " ")
        if !trimmed.isEmpty { return trimmed }
        if let n = item.attachments?.count, n > 0 { return "\(n) attachment\(n == 1 ? "" : "s")" }
        return "Queued message"
    }
}

/// A queued prompt's attachments in a compact horizontal row underneath the message text,
/// scaling down gracefully without upscaling tiny images or cropping wide screenshots.
struct QueuedThumbnails: View {
    let attachments: [Attachment]
    @Environment(\.reviewImage) private var review

    var body: some View {
        let images = attachments.filter { $0.kind == .image }
        let others = attachments.count - images.count
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(images) { image in
                    Button { review.open(image) } label: {
                        QueuedImageTile(attachment: image)
                    }
                    .buttonStyle(.plain)
                    .help("View \(image.name)")
                }
                if others > 0 {
                    Label("\(others) file\(others == 1 ? "" : "s")", systemImage: "paperclip")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.primary.opacity(0.06)))
                }
            }
        }
        .accessibilityIdentifier("queued-thumbnails")
    }
}

struct QueuedImageTile: View {
    let attachment: Attachment
    @State private var image: NSImage?
    private static let maxWidth: CGFloat = 96
    private static let maxHeight: CGFloat = 52

    init(attachment: Attachment) {
        self.attachment = attachment
        _image = State(initialValue: TranscriptImages.cachedThumbnail(attachment.url, maxPixels: 240))
    }

    private func displaySize(for nsImage: NSImage) -> CGSize {
        // Never upscale tiny screenshots/icons beyond their natural @2x logical size.
        let naturalW = max(1, nsImage.size.width / 2)
        let naturalH = max(1, nsImage.size.height / 2)
        let scale = min(1, Self.maxWidth / naturalW, Self.maxHeight / naturalH)
        return CGSize(width: max(28, (naturalW * scale).rounded()), height: max(28, (naturalH * scale).rounded()))
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        Group {
            if let image {
                let sz = displaySize(for: image)
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: sz.width, height: sz.height)
                    .background(Color.primary.opacity(0.05))
                    .clipShape(shape)
                    .overlay(shape.strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.75))
            } else {
                shape
                    .fill(.quaternary.opacity(0.45))
                    .frame(width: 56, height: Self.maxHeight)
            }
        }
        .task(id: attachment.path) {
            guard image == nil else { return }
            image = await TranscriptImages.thumbnail(attachment.url, maxPixels: 240)
        }
    }
}

struct QueuedReorderDropDelegate: DropDelegate {
    let targetID: UUID
    let itemIDs: [UUID]
    @Binding var draggingID: UUID?
    let onReorder: ([UUID]) -> Void

    func validateDrop(info: DropInfo) -> Bool { draggingID != nil }

    func dropEntered(info: DropInfo) {
        guard let dragged = draggingID, dragged != targetID,
              let from = itemIDs.firstIndex(of: dragged),
              let to = itemIDs.firstIndex(of: targetID) else { return }
        var updated = itemIDs
        let moved = updated.remove(at: from)
        updated.insert(moved, at: to)
        withAnimation(.snappy(duration: 0.18)) {
            onReorder(updated)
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

struct QueuedDoubleArrowIconButton: View {
    let label: String
    let help: String
    let style: QueuedActionIconButton.Style
    let identifier: String
    let action: () -> Void
    @State private var hovering = false

    private var iconColor: Color {
        switch style {
        case .filled: return .white
        case .tinted(let accent): return accent
        case .hoverTinted(let accent): return hovering ? accent : .primary
        case .neutral(let emphasized): return (emphasized || hovering) ? .primary : .secondary
        }
    }

    private var fillColor: Color {
        switch style {
        case .filled(let accent): return accent.opacity(hovering ? 0.9 : 1)
        case .tinted(let accent): return accent.opacity(hovering ? 0.28 : 0.18)
        case .hoverTinted(let accent): return hovering ? accent.opacity(0.24) : Color.primary.opacity(0.08)
        case .neutral(let emphasized): return Color.primary.opacity(hovering ? 0.16 : (emphasized ? 0.11 : 0.06))
        }
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: -3) {
                Image(systemName: "arrow.up")
                Image(systemName: "arrow.up")
            }
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(iconColor)
            .frame(width: 28, height: 28)
            .background(Circle().fill(fillColor))
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(help)
        .accessibilityLabel(label)
        .accessibilityIdentifier(identifier)
    }
}

struct QueuedActionIconButton: View {
    enum Style {
        case filled(Color)
        case tinted(Color)
        case hoverTinted(Color)
        case neutral(emphasized: Bool)
    }

    let systemImage: String
    var glyphSize: CGFloat = 12
    let label: String
    let help: String
    let style: Style
    let identifier: String
    let action: () -> Void
    @State private var hovering = false

    private var iconColor: Color {
        switch style {
        case .filled:
            return .white
        case .tinted(let accent):
            return accent
        case .hoverTinted(let accent):
            return hovering ? accent : .primary
        case .neutral(let emphasized):
            return (emphasized || hovering) ? .primary : .secondary
        }
    }

    private var fillColor: Color {
        switch style {
        case .filled(let accent):
            return accent.opacity(hovering ? 1.0 : 0.90)
        case .tinted(let accent):
            return accent.opacity(hovering ? 0.26 : 0.16)
        case .hoverTinted(let accent):
            return hovering ? accent.opacity(0.22) : Color.primary.opacity(0.09)
        case .neutral(let emphasized):
            if emphasized {
                return Color.primary.opacity(hovering ? 0.22 : 0.14)
            }
            return Color.primary.opacity(hovering ? 0.16 : 0.09)
        }
    }

    private var borderColor: Color {
        switch style {
        case .filled(let accent):
            return accent.opacity(0.25)
        case .tinted(let accent):
            return accent.opacity(hovering ? 0.55 : 0.36)
        case .hoverTinted(let accent):
            return hovering ? accent.opacity(0.55) : Color.primary.opacity(0.16)
        case .neutral:
            return Color.primary.opacity(hovering ? 0.24 : 0.14)
        }
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: glyphSize, weight: .semibold))
                .foregroundStyle(iconColor)
                .frame(width: 26, height: 26)
                .background(Circle().fill(fillColor))
                .overlay(Circle().strokeBorder(borderColor, lineWidth: 1))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(help)
        .accessibilityLabel(label)
        .accessibilityIdentifier(identifier)
    }
}

struct DelayedPromptRow: View {
    let prompt: AppModel.DelayedPrompt
    let agent: Backend
    let onRecall: () -> Void
    let onSendNow: () -> Void
    @Environment(\.readerStyle) private var style
    @Environment(\.bubbleTint) private var bubbleTint
    @AppStorage(SendDelayPreference.styleKey) private var styleRaw = SendDelayPreference.defaultStyle.rawValue

    private var delayStyle: SendDelayStyle { SendDelayPreference.style(for: styleRaw) }

    var body: some View {
        let bubbleColor = bubbleTint ?? style.color(for: agent)
        VStack(alignment: .trailing, spacing: 4) {
            HStack(alignment: .center, spacing: 8) {
                TimelineView(.animation) { context in
                    let progress = SendDelayPreference.progress(from: prompt.startedAt, to: prompt.fireAt, now: context.date)
                    VStack(alignment: .trailing, spacing: 4) {
                        if !prompt.attachments.isEmpty {
                            SentAttachments(attachments: prompt.attachments)
                                .delayedAttachmentsStyle(delayStyle, progress: progress)
                        }
                        if !prompt.text.isEmpty {
                            DelayedPromptBubble(
                                style: delayStyle,
                                progress: progress,
                                bubbleColor: bubbleColor,
                                fillOpacity: style.bubbleStrength,
                                cornerRadius: 14,
                                solidBubble: false,
                                animationTime: max(0, context.date.timeIntervalSince(prompt.startedAt))
                            ) {
                                Text(prompt.text)
                                    .font(style.body)
                                    .lineSpacing(style.lineSpacing)
                                    .multilineTextAlignment(.leading)
                                    .padding(.horizontal, 13)
                                    .padding(.vertical, 9)
                            }
                        }
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture { onRecall() }
                .help("Click to recall and edit, or type in the message box to combine with this prompt")

                HStack(spacing: 6) {
                    DelayedPromptActionButton(
                        systemImage: "arrow.uturn.backward",
                        label: "Recall & Edit",
                        help: "Pull back into the message box to edit (Esc or \u{2191})",
                        accent: nil,
                        identifier: "delayed-recall",
                        action: onRecall
                    )
                    DelayedPromptActionButton(
                        systemImage: "arrow.up",
                        label: "Send Now",
                        help: "Send immediately (\u{2318}\u{21A9})",
                        accent: bubbleColor,
                        identifier: "delayed-send-now",
                        action: onSendNow
                    )
                }
            }

            TimelineView(.periodic(from: prompt.startedAt, by: 1)) { context in
                let remaining = SendDelayPreference.remainingSeconds(until: prompt.fireAt, now: context.date)
                Label("Sending in \(remaining)s", systemImage: "clock")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.leading, 40)
        .padding(.top, 6)
    }
}

struct DelayedPromptActionButton: View {
    let systemImage: String
    let label: String
    let help: String
    let accent: Color?
    let identifier: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(accent != nil ? Color.white : Color.primary)
                .frame(width: 28, height: 28)
                .background(
                    Circle().fill(
                        accent.map { $0.opacity(hovering ? 1.0 : 0.88) }
                            ?? Color.primary.opacity(hovering ? 0.16 : 0.09)
                    )
                )
                .overlay(
                    Circle().strokeBorder(
                        accent.map { $0.opacity(0.25) }
                            ?? Color.primary.opacity(hovering ? 0.24 : 0.14),
                        lineWidth: 1
                    )
                )
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(help)
        .accessibilityLabel(label)
        .accessibilityIdentifier(identifier)
    }
}

/// A removable attachment in the composer. Clicking an image or PDF opens notes/markup.
