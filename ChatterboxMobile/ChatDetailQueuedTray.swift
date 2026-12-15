import AVFoundation
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct MobileOfflineQueueTray: View {
    let items: [OfflineQueuedMessage]
    let isFlushing: Bool
    var embedded: Bool = false
    let onRetry: () -> Void
    let onEdit: (UUID) -> Void
    let onRemove: (UUID) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "wifi.slash")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.orange)
                Text(items.count == 1
                     ? "Waiting to connect \u{00B7} will add to queue"
                     : "\(items.count) waiting to connect \u{00B7} will add to queue")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.orange)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button(action: onRetry) {
                    if isFlushing {
                        ProgressView().controlSize(.mini)
                            .frame(width: 26, height: 26)
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.orange)
                            .frame(width: 26, height: 26)
                            .background(Circle().fill(Color.orange.opacity(0.16)))
                            .contentShape(Circle())
                    }
                }
                .buttonStyle(.plain)
                .disabled(isFlushing)
                .accessibilityLabel("Retry sending to queue")
                .accessibilityIdentifier("offline-queued-retry")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)

            Divider().opacity(0.4)

            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(items.enumerated()), id: \.element.id) { idx, item in
                    HStack(alignment: .center, spacing: 8) {
                        VStack(alignment: .leading, spacing: 3) {
                            if !item.text.isEmpty {
                                Text(item.text)
                                    .font(.subheadline)
                                    .foregroundStyle(.primary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            if !item.images.isEmpty {
                                Label("\(item.images.count) attachment\(item.images.count == 1 ? "" : "s")", systemImage: "paperclip")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            if let err = item.lastError, !err.isEmpty {
                                Text(err)
                                    .font(.caption2)
                                    .foregroundStyle(.red)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)

                        Button { onEdit(item.id) } label: {
                            Image(systemName: "pencil")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .frame(width: 28, height: 28)
                                .background(Circle().fill(Color.primary.opacity(0.08)))
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Edit offline prompt")
                        .accessibilityIdentifier("offline-queued-edit")

                        Button { onRemove(item.id) } label: {
                            Image(systemName: "xmark")
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(.secondary)
                                .frame(width: 28, height: 28)
                                .background(Circle().fill(Color.primary.opacity(0.08)))
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Remove offline prompt")
                        .accessibilityIdentifier("offline-queued-remove")
                    }
                    if idx + 1 < items.count { Divider().opacity(0.35) }
                }
            }
            .padding(12)
        }
        .background {
            if embedded {
                Color.orange.opacity(0.08)
            } else {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color(uiColor: .secondarySystemBackground))
                    .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color.orange.opacity(0.08)))
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(Color.orange.opacity(0.45), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                    )
            }
        }
        .padding(.top, embedded ? 0 : 6)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("offline-queued-tray")
    }
}

/// Shared by the composer and individual queued prompts.
struct MobileComposerSendIcon: View {
    let accent: Color
    var canSend = true
    var sending = false

    var body: some View {
        Image(systemName: sending ? "ellipsis" : "arrow.up")
            .font(.system(size: 14, weight: .bold))
            .foregroundStyle(canSend ? Color.white : Color.secondary)
            .frame(width: 30, height: 30)
            .background(Circle().fill(canSend ? accent : Color.primary.opacity(0.11)))
            .frame(width: 32, height: 32)
            .contentShape(Rectangle())
    }
}

struct MobileQueuedMessagesTray: View {
    let items: [Companion.Item]
    let sendAccent: Color
    let isRunning: Bool
    let autoResume: Bool
    let autoResumePausedReason: String?
    let maxHeight: CGFloat
    var embedded: Bool = false
    var collapseToken: Int = 0
    var latestEnqueue: QueueEnqueueEvent? = nil
    var onExpand: (() -> Void)? = nil
    let onToggleAutoResume: (Bool) -> Void
    let onSelectAllAutoSend: (Bool) -> Void
    let onReorder: ([UUID]) -> Void
    let onSend: (UUID) -> Void
    let onSendNext: (UUID) -> Void
    let onSendAll: () -> Void
    let onEdit: (Companion.Item) -> Void
    let onRemove: (UUID) -> Void
    let onClearAll: () -> Void

    @AppStorage(MobileAppearance.queuedKey, store: AppPreferences.defaults) private var queuedColorID = ReaderStyle.queuedDefault
    @State private var expanded = false
    @State private var confirmingClearAll = false
    @State private var expandedActionsItemID: UUID?
    @State private var headerHeight: CGFloat = 88
    @State private var contentHeight: CGFloat = 0
    @State private var draggingID: UUID?
    @State private var localOrder: [UUID]?
    @State private var reorderCommitTask: Task<Void, Never>?
    @State private var trayPulse = false
    @State private var peeking = false
    @State private var flashText: String?
    @State private var shimmerID: UUID?
    @State private var highlightedItemID: UUID?
    @State private var lastHandledEventID: UUID?
    @State private var animationTask: Task<Void, Never>?

    private var accent: Color { ReaderStyle.bubbleColor(queuedColorID) }
    private var orderedItems: [Companion.Item] {
        guard let localOrder, localOrder.count == items.count else { return items }
        let byID = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        let mapped = localOrder.compactMap { byID[$0] }
        return mapped.count == items.count ? mapped : items
    }
    private var sendLabel: String { isRunning ? "Send Now" : "Send" }
    private var armedItem: Companion.Item? { orderedItems.first { $0.sendNext == true } }
    private var selectedCount: Int { orderedItems.filter { $0.sendNext == true }.count }
    private var allSelected: Bool { !orderedItems.isEmpty && selectedCount == orderedItems.count }
    private var isPaused: Bool { autoResume && autoResumePausedReason != nil }
    private var isSingle: Bool { orderedItems.count == 1 }
    private var maxBodyHeight: CGFloat { max(72, maxHeight - (isSingle ? 0 : headerHeight) - 2) }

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
        .onChange(of: collapseToken) {
            if expanded {
                withAnimation(.snappy(duration: 0.2)) { expanded = false }
            }
        }
        .onChange(of: expanded) { _, isExpanded in
            if isExpanded { onExpand?() }
            else { expandedActionsItemID = nil }
        }
        .onChange(of: items.map(\.id)) { _, ids in
            if let active = expandedActionsItemID, !ids.contains(active) {
                expandedActionsItemID = nil
            }
            if let localOrder, localOrder == ids || Set(localOrder) != Set(ids) {
                self.localOrder = nil
            }
        }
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
                highlightedItemID = orderedItems.last?.id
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
        let current = orderedItems.map(\.id)
        let target = index + delta
        guard target >= 0, target < current.count else { return }
        var ids = current
        let moved = ids.remove(at: index)
        ids.insert(moved, at: target)
        withAnimation(.snappy(duration: 0.18)) {
            localOrder = ids
        }
        onReorder(ids)
    }

    private func updateLocalOrder(_ ids: [UUID]) {
        localOrder = ids
        reorderCommitTask?.cancel()
        reorderCommitTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(450))
            guard !Task.isCancelled else { return }
            commitPendingReorder()
        }
    }

    private func commitPendingReorder() {
        reorderCommitTask?.cancel()
        reorderCommitTask = nil
        draggingID = nil
        if let pending = localOrder, pending != items.map(\.id) {
            onReorder(pending)
        }
    }

    private var autoResumeToggleButton: some View {
        MobileQueuedActionIconButton(
            systemImage: isPaused ? "pause.fill" : "repeat",
            glyphSize: 13,
            buttonSize: 28,
            hitSize: 32,
            label: autoResume ? (isPaused ? "Auto-resume paused" : "Auto-resume on") : "Auto-resume off",
            hint: autoResume
                ? "Auto-sends selected queued prompts after each turn; tap to turn off"
                : "Turn on Auto-resume for queued prompts",
            style: autoResume ? .filled(isPaused ? Color.orange : accent) : .neutral(emphasized: true),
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
        MobileQueuedDoubleArrowIconButton(
            buttonSize: 28,
            hitSize: 32,
            label: isRunning ? "Send All Now" : "Send All",
            hint: isRunning ? "Stops the current turn and sends all queued messages together" : "Sends all queued messages together",
            style: expanded && !autoResume ? .filled(accent) : .neutral(emphasized: true),
            identifier: "queued-send-all",
            action: onSendAll
        )
    }

    @ViewBuilder
    private func moreButton(for item: Companion.Item) -> some View {
        let isOpen = expandedActionsItemID == item.id
        MobileQueuedActionIconButton(
            systemImage: "ellipsis",
            glyphSize: 13,
            buttonSize: 28,
            hitSize: 32,
            label: isOpen ? "Hide prompt actions" : "Prompt actions",
            hint: "Shows send, reorder, and delete options below this prompt",
            style: isOpen ? .tinted(accent) : .neutral(emphasized: true),
            identifier: "queued-item-more"
        ) {
            withAnimation(.snappy(duration: 0.2)) {
                expandedActionsItemID = isOpen ? nil : item.id
            }
        }
    }

    @ViewBuilder
    private func inlineActionPill(
        title: String,
        systemImage: String,
        style: MobileQueuedActionIconButton.Style,
        label: String,
        hint: String,
        identifier: String,
        action: @escaping () -> Void
    ) -> some View {
        let fg: Color = {
            switch style {
            case .filled: return .white
            case .tinted(let c): return c
            case .neutral(let emphasized): return emphasized ? .primary : .secondary
            case .destructive: return .red
            }
        }()
        let fill: Color = {
            switch style {
            case .filled(let c): return c
            case .tinted(let c): return c.opacity(0.18)
            case .neutral(let emphasized): return Color.primary.opacity(emphasized ? 0.13 : 0.08)
            case .destructive: return Color.red.opacity(0.16)
            }
        }()
        let border: Color = {
            switch style {
            case .filled(let c): return c.opacity(0.28)
            case .tinted(let c): return c.opacity(0.4)
            case .neutral: return Color.primary.opacity(0.14)
            case .destructive: return Color.red.opacity(0.32)
            }
        }()
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: systemImage)
                    .font(.system(size: 11.5, weight: .semibold))
                Text(title)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(fg)
            .padding(.horizontal, 11)
            .frame(height: 30)
            .background(Capsule().fill(fill))
            .overlay(Capsule().strokeBorder(border, lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityHint(hint)
        .accessibilityIdentifier(identifier)
    }

    /// Inline action strip that slides open directly below the prompt row (never covering its text).
    @ViewBuilder
    private func inlineActionStrip(for item: Companion.Item, index: Int?) -> some View {
        let isNext = isRunning && item.sendNext == true
        HStack(spacing: 6) {
            MobileQueuedActionIconButton(
                systemImage: "trash",
                glyphSize: 12,
                buttonSize: 30,
                hitSize: 32,
                label: "Remove queued message",
                hint: "Removes this message from the queue",
                style: .destructive,
                identifier: "queued-remove"
            ) {
                withAnimation(.snappy(duration: 0.18)) { expandedActionsItemID = nil }
                onRemove(item.id)
            }

            if let index, orderedItems.count > 1 {
                Spacer(minLength: 4)
                if index > 0 {
                    MobileQueuedActionIconButton(
                        systemImage: "chevron.up",
                        glyphSize: 12,
                        buttonSize: 30,
                        hitSize: 32,
                        label: "Move up",
                        hint: "Moves this prompt earlier in the queue",
                        style: .neutral(emphasized: true),
                        identifier: "queued-move-up"
                    ) {
                        moveItem(at: index, by: -1)
                    }
                }
                if index + 1 < orderedItems.count {
                    MobileQueuedActionIconButton(
                        systemImage: "chevron.down",
                        glyphSize: 12,
                        buttonSize: 30,
                        hitSize: 32,
                        label: "Move down",
                        hint: "Moves this prompt later in the queue",
                        style: .neutral(emphasized: true),
                        identifier: "queued-move-down"
                    ) {
                        moveItem(at: index, by: 1)
                    }
                }
            }

            Spacer(minLength: 4)

            if isRunning && !autoResume {
                inlineActionPill(
                    title: isNext ? "Next ✓" : "Next",
                    systemImage: "arrow.turn.down.right",
                    style: isNext ? .filled(accent) : .neutral(emphasized: true),
                    label: isNext ? "Sending Next" : "Send Next",
                    hint: isNext
                        ? "Auto-sends after this turn finishes; tap to cancel"
                        : "Auto-sends right after the current turn finishes",
                    identifier: "queued-send-next"
                ) {
                    withAnimation(.snappy(duration: 0.18)) { expandedActionsItemID = nil }
                    onSendNext(item.id)
                }
            }

            Button {
                withAnimation(.snappy(duration: 0.18)) { expandedActionsItemID = nil }
                onSend(item.id)
            } label: {
                MobileComposerSendIcon(accent: sendAccent)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(sendLabel)
            .accessibilityHint(isRunning ? "Stops the current turn and sends immediately" : "Sends the queued message")
            .accessibilityIdentifier("queued-send-now")
        }
        .padding(.top, 6)
        .padding(.bottom, 2)
        .transition(.opacity.combined(with: .move(edge: .top)))
    }

    private func dragPreviewCard(idx: Int, item: Companion.Item, isSelected: Bool, isNext: Bool) -> some View {
        HStack(spacing: 8) {
            rowLeadingBadge(idx: idx, item: item, isSelected: isSelected, isNext: isNext)
            Text(previewText(for: item))
                .font(.subheadline)
                .foregroundStyle(.primary)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: "line.3.horizontal")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(minWidth: 260)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(uiColor: .secondarySystemBackground))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(accent.opacity(0.16)))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(accent.opacity(0.5), lineWidth: 1))
        )
    }

    private func scheduled(_ item: Companion.Item) -> Bool {
        item.sendNext == true && (isRunning || autoResume) && !isPaused
    }

    /// Keep the send state visible after the brief enqueue animation ends.
    @ViewBuilder
    private func sendHighlight(for item: Companion.Item, single: Bool) -> some View {
        if scheduled(item) {
            RoundedRectangle(cornerRadius: single ? 0 : 10, style: .continuous)
                .fill(accent.opacity(single ? 0.08 : 0.13))
                .padding(.horizontal, single ? 0 : -9)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    private var sendingNextBadge: some View {
        Image(systemName: "arrow.turn.down.right")
            .font(.system(size: 10.5, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: 20, height: 20)
            .background(Circle().fill(accent))
            .accessibilityLabel("Sending next")
            .accessibilityIdentifier("queued-sending-next-icon")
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
                .background { sendHighlight(for: singleItem, single: true) }
            } else {
                // Header bar for 2+ queued prompts: Auto-resume far left, count, Send All + chevron on right;
                // tapping anywhere on the header bar toggles expand/collapse (Shelby, 2026-12-08).
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 8) {
                        autoResumeToggleButton

                        Text(headerTitle)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(isPaused ? Color.orange : (autoResume ? accent : .primary))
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
                            .frame(width: 22, height: 28)
                            .allowsHitTesting(false)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)

                    if !expanded, let reason = autoResumePausedReason, autoResume {
                        Text(reason)
                            .font(.caption)
                            .foregroundStyle(Color.orange)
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
                    .accessibilityLabel(expanded ? "Minimize queued messages" : "Expand queued messages")
                    .accessibilityIdentifier("queued-toggle")
                    // Clearing them all: long-press the header, out of the header's buttons.
                    .contextMenu {
                        Button("Clear All \(items.count) Queued", systemImage: "trash", role: .destructive) {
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
                } else if peeking, let newest = orderedItems.last {
                    Divider().opacity(0.45)
                    HStack(spacing: 8) {
                        Text("\(orderedItems.count)")
                            .font(.caption2.weight(.bold).monospacedDigit())
                            .foregroundStyle(.white)
                            .frame(width: 18, height: 18)
                            .background(Circle().fill(accent))
                        Text(newest.text.isEmpty ? "Attachment" : newest.text)
                            .font(.subheadline)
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
                (isPaused ? Color.orange : accent).opacity(trayPulse ? 0.22 : ((isSingle && isNextArmed) || autoResume ? 0.14 : 0.08))
            } else {
                ZStack {
                    if !expanded && !isSingle {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(accent.opacity(0.06))
                            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(accent.opacity(0.24), lineWidth: 1))
                            .padding(.horizontal, 6)
                            .offset(y: 4)
                    }
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(Color(uiColor: .secondarySystemBackground))
                        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).fill((isPaused ? Color.orange : accent).opacity((isSingle && isNextArmed) || autoResume ? 0.14 : 0.08)))
                        .overlay(
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .strokeBorder(
                                    (isPaused ? Color.orange : accent).opacity((isSingle && isNextArmed) || autoResume ? 0.6 : 0.35),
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
    private func expandedBody(singleItem: Companion.Item?) -> some View {
        if let singleItem {
            VStack(alignment: .leading, spacing: 0) {
                if autoResume {
                    autoResumeSubbar(singleItem: singleItem)
                        .padding(.bottom, 8)
                }
                HStack(alignment: .top, spacing: 8) {
                    if scheduled(singleItem) && !autoResume {
                        sendingNextBadge
                            .frame(height: 32)
                    }
                    Button {
                        expandedActionsItemID = nil
                        onEdit(singleItem)
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            if !singleItem.text.isEmpty {
                                Text(singleItem.text)
                                    .font(.subheadline)
                                    .foregroundStyle(autoResume && singleItem.sendNext != true ? .secondary : .primary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            if !singleItem.attachments.isEmpty {
                                Label("\(singleItem.attachments.count) attachment\(singleItem.attachments.count == 1 ? "" : "s")", systemImage: "paperclip")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 6)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityValue(scheduled(singleItem) ? "Sending next" : "")
                    .accessibilityHint("Tap to edit in message box")
                    moreButton(for: singleItem)
                }
                .frame(minHeight: embedded ? 32 : 38)

                if expandedActionsItemID == singleItem.id {
                    inlineActionStrip(for: singleItem, index: nil)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, embedded ? 9 : 12)
            .background(highlightedItemID == singleItem.id ? accent.opacity(0.18) : Color.clear)
        } else {
            let currentItems = orderedItems
            VStack(alignment: .leading, spacing: 8) {
                if autoResume {
                    autoResumeSubbar(singleItem: nil)
                    Divider().opacity(0.35)
                }
                ForEach(Array(currentItems.enumerated()), id: \.element.id) { idx, item in
                    let isSelected = item.sendNext == true
                    let isNext = isRunning && isSelected
                    let isDragging = draggingID == item.id
                    VStack(alignment: .leading, spacing: 0) {
                        // Top-aligned (Shelby, 2026-12-09): the number and ⋯ sit on the first
                        // line of the prompt, however many lines it runs.
                        HStack(alignment: .top, spacing: 8) {
                            rowLeadingBadge(idx: idx, item: item, isSelected: isSelected, isNext: isNext)
                                .frame(height: 32)
                            Button {
                                expandedActionsItemID = nil
                                onEdit(item)
                            } label: {
                                rowTextBody(item: item, isSelected: isSelected)
                                    .padding(.top, 6)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityValue(scheduled(item) ? (autoResume ? "Selected for Auto-resume" : "Sending next") : "")
                            .accessibilityHint("Tap to edit in message box; touch and hold to reorder")
                            moreButton(for: item)
                        }
                        .frame(minHeight: 38)

                        if expandedActionsItemID == item.id {
                            inlineActionStrip(for: item, index: idx)
                        }
                    }
                    .padding(.vertical, 2)
                    .opacity(isDragging ? 0.35 : 1)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(isDragging ? accent.opacity(0.12) : (highlightedItemID == item.id ? accent.opacity(0.18) : Color.clear))
                    )
                    .background { sendHighlight(for: item, single: false) }
                    .contentShape(Rectangle())
                    .onDrag {
                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                        expandedActionsItemID = nil
                        draggingID = item.id
                        localOrder = currentItems.map(\.id)
                        return NSItemProvider(object: item.id.uuidString as NSString)
                    } preview: {
                        dragPreviewCard(idx: idx, item: item, isSelected: isSelected, isNext: isNext)
                    }
                    .onDrop(of: [.plainText], delegate: MobileQueuedReorderDropDelegate(
                        targetID: item.id,
                        itemIDs: currentItems.map(\.id),
                        draggingID: $draggingID,
                        onLocalReorder: { updateLocalOrder($0) },
                        onCommit: { commitPendingReorder() }
                    ))
                    if idx + 1 < currentItems.count { Divider().opacity(0.35) }
                }
            }
            .padding(12)
        }
    }

    @ViewBuilder
    private func rowLeadingBadge(idx: Int, item: Companion.Item, isSelected: Bool, isNext: Bool) -> some View {
        if autoResume {
            Button { onSendNext(item.id) } label: {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(isSelected ? accent : .secondary)
                    .frame(width: 22, height: 22)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isSelected ? "Selected for Auto-resume" : "Not selected for Auto-resume")
            .accessibilityIdentifier("queued-auto-checkbox")
        } else if isNext && !isPaused {
            sendingNextBadge
        } else {
            Text("\(idx + 1)")
                .font(.caption2.weight(.bold).monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 20, height: 20)
                .background(Circle().fill(Color.primary.opacity(0.10)))
        }
    }

    private func rowTextBody(item: Companion.Item, isSelected: Bool) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            if !item.text.isEmpty {
                Text(item.text)
                    .font(.subheadline)
                    .foregroundStyle(autoResume && !isSelected ? .secondary : .primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !item.attachments.isEmpty {
                Label("\(item.attachments.count) attachment\(item.attachments.count == 1 ? "" : "s")", systemImage: "paperclip")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func autoResumeSubbar(singleItem: Companion.Item?) -> some View {
        HStack(spacing: 8) {
            if let reason = autoResumePausedReason {
                Label("\(reason) — reply to continue", systemImage: "pause.circle.fill")
                    .font(.caption)
                    .foregroundStyle(Color.orange)
            } else if let singleItem {
                Button { onSendNext(singleItem.id) } label: {
                    HStack(spacing: 6) {
                        Image(systemName: singleItem.sendNext == true ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(singleItem.sendNext == true ? accent : .secondary)
                        Text(singleItem.sendNext == true
                             ? "Auto-sends after turn (unless reply needs you)"
                             : "Skipped — tap to include")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("queued-auto-checkbox")
            } else {
                Text("Checked prompts run in order · pauses if needed")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            if singleItem != nil {
                Button("Off") { onToggleAutoResume(false) }
                    .buttonStyle(.plain)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(accent)
            } else {
                if !isRunning, let firstSelected = armedItem {
                    Button { onSend(firstSelected.id) } label: {
                        Text("Start")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(accent, in: Capsule())
                            .foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)
                }
                Button(allSelected ? "None" : "All") {
                    onSelectAllAutoSend(!allSelected)
                }
                .buttonStyle(.plain)
                .font(.caption.weight(.semibold))
                .foregroundStyle(accent)
                .accessibilityIdentifier("queued-auto-select-all")
            }
        }
    }

    private func previewText(for item: Companion.Item) -> String {
        let trimmed = item.text.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\n", with: " ")
        if !trimmed.isEmpty { return trimmed }
        if !item.attachments.isEmpty { return "\(item.attachments.count) attachment\(item.attachments.count == 1 ? "" : "s")" }
        return "Queued message"
    }
}

struct MobileQueuedReorderDropDelegate: DropDelegate {
    let targetID: UUID
    let itemIDs: [UUID]
    @Binding var draggingID: UUID?
    let onLocalReorder: ([UUID]) -> Void
    let onCommit: () -> Void

    func validateDrop(info: DropInfo) -> Bool { draggingID != nil }

    func dropEntered(info: DropInfo) {
        guard let dragged = draggingID, dragged != targetID,
              let from = itemIDs.firstIndex(of: dragged),
              let to = itemIDs.firstIndex(of: targetID) else { return }
        var updated = itemIDs
        let moved = updated.remove(at: from)
        updated.insert(moved, at: to)
        UISelectionFeedbackGenerator().selectionChanged()
        withAnimation(.snappy(duration: 0.18)) {
            onLocalReorder(updated)
        }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: draggingID != nil ? .move : .cancel)
    }

    func performDrop(info: DropInfo) -> Bool {
        let handled = draggingID != nil
        onCommit()
        return handled
    }
}

struct MobileQueuedDoubleArrowIconButton: View {
    var buttonSize: CGFloat = 32
    var hitSize: CGFloat = 36
    let label: String
    let hint: String
    let style: MobileQueuedActionIconButton.Style
    let identifier: String
    let action: () -> Void

    private var iconColor: Color {
        switch style {
        case .filled: return .white
        case .tinted(let accent): return accent
        case .neutral(let emphasized): return emphasized ? .primary : .secondary
        case .destructive: return .red
        }
    }

    private var fillColor: Color {
        switch style {
        case .filled(let accent): return accent
        case .tinted(let accent): return accent.opacity(0.18)
        case .neutral(let emphasized): return Color.primary.opacity(emphasized ? 0.14 : 0.09)
        case .destructive: return Color.red.opacity(0.16)
        }
    }

    private var borderColor: Color {
        switch style {
        case .filled(let accent): return accent.opacity(0.25)
        case .tinted(let accent): return accent.opacity(0.38)
        case .neutral: return Color.primary.opacity(0.15)
        case .destructive: return Color.red.opacity(0.32)
        }
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: -3.5) {
                Image(systemName: "arrow.up")
                Image(systemName: "arrow.up")
            }
            .font(.system(size: buttonSize <= 28 ? 11.5 : 13, weight: .semibold))
            .foregroundStyle(iconColor)
            .frame(width: buttonSize, height: buttonSize)
            .background(Circle().fill(fillColor))
            .overlay(Circle().strokeBorder(borderColor, lineWidth: 1))
            .frame(width: hitSize, height: hitSize)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityHint(hint)
        .accessibilityIdentifier(identifier)
    }
}

struct MobileQueuedActionIconButton: View {
    enum Style {
        case filled(Color)
        case tinted(Color)
        case neutral(emphasized: Bool)
        case destructive
    }

    let systemImage: String
    var glyphSize: CGFloat = 14
    var buttonSize: CGFloat = 32
    var hitSize: CGFloat = 36
    let label: String
    let hint: String
    let style: Style
    let identifier: String
    let action: () -> Void

    private var iconColor: Color {
        switch style {
        case .filled:
            return .white
        case .tinted(let accent):
            return accent
        case .neutral(let emphasized):
            return emphasized ? .primary : .secondary
        case .destructive:
            return .red
        }
    }

    private var fillColor: Color {
        switch style {
        case .filled(let accent):
            return accent
        case .tinted(let accent):
            return accent.opacity(0.18)
        case .neutral(let emphasized):
            return Color.primary.opacity(emphasized ? 0.14 : 0.09)
        case .destructive:
            return Color.red.opacity(0.16)
        }
    }

    private var borderColor: Color {
        switch style {
        case .filled(let accent):
            return accent.opacity(0.25)
        case .tinted(let accent):
            return accent.opacity(0.38)
        case .neutral:
            return Color.primary.opacity(0.15)
        case .destructive:
            return Color.red.opacity(0.32)
        }
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: glyphSize, weight: .semibold))
                .foregroundStyle(iconColor)
                .frame(width: buttonSize, height: buttonSize)
                .background(Circle().fill(fillColor))
                .overlay(Circle().strokeBorder(borderColor, lineWidth: 1))
                .frame(width: hitSize, height: hitSize)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityHint(hint)
        .accessibilityIdentifier(identifier)
    }
}

struct MobileDelayedPromptRow: View {
    let prompt: MobileStore.MobileDelayedPrompt
    let backend: String
    let onRecall: () -> Void
    let onSendNow: () -> Void
    @AppStorage(SendDelayPreference.styleKey) private var styleRaw = SendDelayPreference.defaultStyle.rawValue

    private var delayStyle: SendDelayStyle { SendDelayPreference.style(for: styleRaw) }

    var body: some View {
        let bubbleColor = MobileConversationStyle.bubble(for: backend)
        TimelineView(.animation) { context in
            let progress = SendDelayPreference.progress(from: prompt.startedAt, to: prompt.fireAt, now: context.date)
            let remaining = SendDelayPreference.remainingSeconds(until: prompt.fireAt, now: context.date)
            VStack(alignment: .trailing, spacing: 4) {
                HStack(alignment: .bottom, spacing: 4) {
                    VStack(alignment: .trailing, spacing: 6) {
                        if !prompt.text.isEmpty {
                            DelayedPromptBubble(
                                style: delayStyle,
                                progress: progress,
                                bubbleColor: bubbleColor,
                                fillOpacity: 1.0,
                                cornerRadius: 20,
                                solidBubble: true,
                                animationTime: max(0, context.date.timeIntervalSince(prompt.startedAt))
                            ) {
                                Text(prompt.text)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 9)
                                    .foregroundStyle(.white)
                            }
                        }
                        if !prompt.images.isEmpty {
                            HStack(spacing: 6) {
                                ForEach(prompt.images) { pending in
                                    Image(uiImage: pending.preview)
                                        .resizable().aspectRatio(contentMode: .fill)
                                        .frame(width: 56, height: 56)
                                        .clipShape(RoundedRectangle(cornerRadius: 8))
                                }
                            }
                            .delayedAttachmentsStyle(delayStyle, progress: progress)
                        }
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { onRecall() }

                    HStack(spacing: 2) {
                        Button(action: onRecall) {
                            Image(systemName: "arrow.uturn.backward")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(.primary)
                                .frame(width: 30, height: 30)
                                .background(Circle().fill(Color.primary.opacity(0.10)))
                                .overlay(Circle().strokeBorder(Color.primary.opacity(0.16), lineWidth: 1))
                                .frame(width: 36, height: 36, alignment: .bottom)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Recall & Edit")
                        .accessibilityHint("Pulls the message back into the message box to edit")
                        .accessibilityIdentifier("delayed-recall")

                        Button(action: onSendNow) {
                            Image(systemName: "arrow.up")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundStyle(.white)
                                .frame(width: 30, height: 30)
                                .background(Circle().fill(bubbleColor))
                                .frame(width: 36, height: 36, alignment: .bottom)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Send Now")
                        .accessibilityHint("Sends the message immediately")
                        .accessibilityIdentifier("delayed-send-now")
                    }
                }

                Label("Sending in \(remaining)s", systemImage: "clock")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    // End the countdown under the bubble and leave the lower-right
                    // corner clear for the floating keyboard button.
                    .padding(.trailing, 36 + 2 + 36 + 4)
                    .frame(minHeight: 28, alignment: .topTrailing)
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.leading, 16)
    }
}

/// One row of the transcript, styled like the Mac's.
