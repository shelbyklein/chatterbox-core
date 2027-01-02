import AVFoundation
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

enum MobileNoticeReport {
    static func isRich(_ text: String) -> Bool {
        text.contains("\n") || text.contains("**") || text.contains("```") || text.count > 160
    }

    static func split(_ text: String) -> (title: String, body: String, preview: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var title = "Update"
        var body = trimmed
        if let range = trimmed.range(of: ": ") {
            let prefix = String(trimmed[..<range.lowerBound])
            if !prefix.isEmpty, prefix.count <= 60, !prefix.contains("\n"), !prefix.contains("**"), !prefix.contains("```") {
                title = prefix
                body = String(trimmed[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        let firstLine = body
            .split(separator: "\n", omittingEmptySubsequences: true)
            .first
            .map { String($0).replacingOccurrences(of: "**", with: "") } ?? body
        return (title, body, firstLine)
    }
}

struct MobileNoticeReportCard: View {
    let text: String
    let replyActions: ReplyActionContext?
    @State private var collapsed = false

    private var parsed: (title: String, body: String, preview: String) { MobileNoticeReport.split(text) }
    private var iconName: String {
        let lower = parsed.title.lowercased()
        if lower.contains("automation") || lower.contains("check now") { return "clock.arrow.circlepath" }
        return "sparkles"
    }

    var body: some View {
        let parts = parsed
        VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(.easeOut(duration: 0.16)) { collapsed.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: iconName)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                    Text(parts.title)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    Image(systemName: collapsed ? "chevron.down" : "chevron.up")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(parts.title), \(collapsed ? "collapsed" : "expanded")")

            if collapsed {
                Text(parts.preview)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .onTapGesture { withAnimation(.easeOut(duration: 0.16)) { collapsed = false } }
            } else {
                MarkdownText(text: parts.body, isStreaming: false)
                    .opacity(0.92)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .environment(\.replyActions, replyActions)
            }
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.primary.opacity(0.04)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.primary.opacity(0.08), lineWidth: 1))
        .contextMenu {
            Button { UIPasteboard.general.string = parts.body } label: { Label("Copy Report", systemImage: "doc.on.doc") }
        }
    }
}

/// A finished turn can be read from its first line before jumping to the end.
struct MobileReplyTarget {
    let rows: [Companion.Item]

    func start() -> Companion.Item? {
        // As in keepingRecentTurns, a promptless history can be separate
        // automated replies. Don't fold them all into one answer.
        let hasPrompt = rows.contains { $0.kind == .user }
        var first: Companion.Item?
        var foundText = false
        for item in rows.reversed() {
            if item.kind == .user { break }
            if item.kind == .assistant, !item.isCommentary,
               !item.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !item.attachments.isEmpty {
                // An automated turn can follow another without a visible user prompt.
                if foundText && item.workedSeconds != nil { break }
                if item.isStreaming { continue }
                first = item
                foundText = true
            } else if item.kind == .image, !item.attachments.isEmpty || !item.text.isEmpty {
                first = item
            }
            if !hasPrompt, first != nil { break }
        }
        return first
    }
}

/// Ordered jump stops for stepping upward through a transcript: every visible user prompt
/// and the first row of each final assistant reply (skipping intermediate tool/thought rows).
struct MobileTurnTargets {
    let rows: [Companion.Item]

    func stops() -> [Companion.Item] {
        var result: [Companion.Item] = []
        var inReply = false
        for item in rows {
            switch item.kind {
            case .user:
                let hasContent = !item.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !item.attachments.isEmpty
                if hasContent {
                    result.append(item)
                }
                inReply = false
            case .assistant:
                guard !item.isCommentary, !item.isStreaming else { continue }
                let hasContent = !item.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !item.attachments.isEmpty
                guard hasContent else { continue }
                // A promptless automated turn can follow another when separated by workedSeconds.
                if !inReply {
                    result.append(item)
                    inReply = true
                }
                if item.workedSeconds != nil {
                    inReply = false
                }
            case .image:
                if !item.attachments.isEmpty || !item.text.isEmpty {
                    if !inReply {
                        result.append(item)
                        inReply = true
                    }
                }
            default:
                continue
            }
        }
        return result
    }
}

/// Isolates transcript layout from the screen's navigation and attachment presentation.
struct MobileTranscriptRows: View, Equatable {
    let items: [Companion.Item]
    let chat: UUID
    let backend: String
    let actions: ItemActions
    let replyJumpID: UUID?
    let scrollWork: ScrollWork
    let jumpHeight: CGFloat

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.chat == rhs.chat
            && lhs.backend == rhs.backend
            && lhs.replyJumpID == rhs.replyJumpID
            && lhs.jumpHeight == rhs.jumpHeight
            && lhs.actions.context == rhs.actions.context
            && lhs.items == rhs.items
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            rows(in: items[...])
            if let gap = replyJumpTailPadding, gap > 0 {
                Color.clear.frame(height: gap)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Extra space below a short reply on the first down-arrow tap so its first line sits at the
    /// top of the viewport, without moving rows between separate ForEach containers.
    private var replyJumpTailPadding: CGFloat? {
        guard let replyJumpID,
              let start = items.lastIndex(where: { $0.id == replyJumpID }),
              jumpHeight > 14 else { return nil }
        if let occupied = scrollWork.measuredSpan(from: start, in: items) {
            // Account for the 8pt top padding added while replyJumpID is active and the 14pt stack gap.
            let needed = jumpHeight - (occupied + 8) - 14
            return needed > 0 ? needed : nil
        }
        return jumpHeight - 14
    }

    private func rows(in slice: ArraySlice<Companion.Item>) -> some View {
        ForEach(Array(zip(slice.indices, slice)), id: \.1.id) { index, item in
            row(item, index: index)
        }
    }

    private func row(_ item: Companion.Item, index: Int) -> some View {
        ItemRow(item: item, chat: chat, backend: backend, actions: actions,
                replyActions: (item.kind == .assistant || item.kind == .notice) && ReplyActions.containsInteractiveBlock(item.text) ? replyActions(for: item.id) : nil,
                isRecent: index >= items.count - 4)
        .equatable()
        .padding(.top, item.id == replyJumpID ? 8 : 0)
        .id(item.id)
        .onGeometryChange(for: CGRect.self) { geo in
            geo.frame(in: .named("transcriptContent"))
        } action: { frame in
            scrollWork.measured(item.id, frame: frame)
        }
    }

    /// A reply's ```actions buttons: live only while it's the newest reply, with nothing sent after it.
    private func replyActions(for id: UUID) -> ReplyActionContext? {
        guard let index = items.lastIndex(where: { $0.id == id }) else { return nil }
        let turns = items[(index + 1)...].lazy.map { item -> ReplyActions.Turn in
            switch item.kind {
            // Unsent queued prompts haven't been sent to the conversation yet, so action buttons stay live.
            case .user: return item.isQueued ? .other : .user(item.text)
            case .assistant: return .reply
            default: return .other
            }
        }
        return ReplyActionContext(
            state: ReplyActions.state(following: turns),
            send: actions.send,
            tint: MobileConversationStyle.accent(for: backend),
            copyToPrompt: actions.copyToPrompt
        )
    }
}
struct ItemRow: View, Equatable {
    @Environment(\.horizontalSizeClass) private var sizeClass
    let item: Companion.Item
    let chat: UUID
    let backend: String
    let actions: ItemActions
    var replyActions: ReplyActionContext? = nil
    /// True for the newest few rows at the bottom of the chat so their images never stall on a
    /// missed SwiftUI visibility callback.
    var isRecent: Bool = false

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.item == rhs.item
            && lhs.chat == rhs.chat
            && lhs.backend == rhs.backend
            && lhs.actions.context == rhs.actions.context
            && lhs.replyActions?.state == rhs.replyActions?.state
            && lhs.isRecent == rhs.isRecent
    }

    var body: some View {
        switch item.kind {
        case .user:
            VStack(alignment: .trailing, spacing: 6) {
                if !item.text.isEmpty {
                    Text(item.text)
                        .textSelection(.enabled)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .foregroundStyle(.white)
                        .background(RoundedRectangle(cornerRadius: 20).fill(MobileConversationStyle.bubble(for: backend)))
                }
                images
                if item.isQueued {
                    HStack(spacing: 8) {
                        Text("Queued").font(.caption2).foregroundStyle(.secondary)
                        Button("Send Now") { actions.sendQueuedNow(item.id) }
                            .font(.caption2.weight(.semibold))
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.leading, 40)

        case .assistant:
            if item.isCommentary {
                MarkdownText(text: item.text)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    MarkdownText(text: item.text, isStreaming: item.isStreaming)
                        .environment(\.replyActions, replyActions)
                        .environment(\.onEditDraft, (!item.isStreaming ? actions.editItem : nil).map { edit in
                            { draftIndex, newDraft in
                                if let updated = DraftCard.replacingDraft(at: draftIndex, in: item.text, with: newDraft) {
                                    edit(item.id, updated)
                                }
                            }
                        })
                    // Animations the reply points to, playing.
                    ForEach(item.attachments.filter { !$0.isImage && RemoteMedia.isMedia($0) }) { file in
                        RemoteMedia(file: file, chat: chat)
                    }
                    // Screenshots and renders it points to, to view and save.
                    images
                    HStack(spacing: 14) {
                        if let seconds = item.workedSeconds {
                            Label("Worked for \(durationText(seconds))", systemImage: "clock")
                        }
                        // Selecting stops at each paragraph; this copies the whole reply.
                        Button { UIPasteboard.general.string = item.text } label: { Label("Copy", systemImage: "doc.on.doc") }
                            .buttonStyle(.borderless)
                        if !item.isStreaming { MobileReadAloudButton(id: item.id, text: item.text, title: "Reply from \(Backend.label(backend))") }
                    }
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

        case .thought:
            if !item.text.isEmpty { ThoughtRow(text: item.text) }

        case .tool:
            ToolRow(item: item)

        case .plan:
            if let steps = item.planSteps, !steps.isEmpty { PlanCard(steps: steps) }

        case .shell:
            ShellRow(item: item)

        case .image:
            VStack(alignment: .leading, spacing: 6) {
                images
                ForEach(item.attachments.filter(RemotePreview.isPreviewable)) { file in
                    if MobileReportCard.shows(file) { MobileReportCard(file: file, chat: chat) }
                    else { RemotePreview(file: file, chat: chat) }
                }
                ForEach(item.attachments.filter { !$0.isImage && RemoteMedia.isMedia($0) }) { file in
                    RemoteMedia(file: file, chat: chat)
                }
                if !item.text.isEmpty { Text(item.text).font(.caption).foregroundStyle(.secondary) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

        case .approval:
            if let approval = item.approval {
                ApprovalCard(item: item, approval: approval, context: actions.context) { actions.decide(item.id, $0) }
            }

        case .questions:
            if let questions = item.questions, !questions.isEmpty {
                QuestionsCard(item: item, questions: questions, copyToPrompt: actions.copyToPrompt) { actions.answer(item.id, $0) }
            }

        case .notice:
            if item.detail == ContextEdit.marker {
                ContextEditCard(text: item.text)
            } else if MobileNoticeReport.isRich(item.text) {
                MobileNoticeReportCard(text: item.text, replyActions: replyActions)
            } else {
                HStack(spacing: 8) {
                    Rectangle().fill(Color.primary.opacity(0.08)).frame(height: 0.5)
                    Text(item.text)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .layoutPriority(1)
                    Rectangle().fill(Color.primary.opacity(0.08)).frame(height: 0.5)
                }
                .padding(.vertical, 2)
            }
        }
    }

    @ViewBuilder
    private var images: some View {
        ForEach(item.attachments.filter { $0.mediaType == "application/pdf" || ($0.name as NSString).pathExtension.lowercased() == "pdf" }) { file in
            MobilePDFButton(file: file, chat: chat)
        }
        let imageFiles = item.attachments.filter(\.isImage)
        let gifs = imageFiles.filter { ($0.name as NSString).pathExtension.lowercased() == "gif" }
        let stills = imageFiles.filter { ($0.name as NSString).pathExtension.lowercased() != "gif" }
        // A GIF plays; other images are pictures to view and mark up (in a multi-column grid when 2+).
        ForEach(gifs) { file in
            RemoteMedia(file: file, chat: chat)
        }
        if stills.count == 1, let file = stills.first {
            RemoteImage(file: file, chat: chat, isRecent: isRecent, onMarkUp: actions.markUp)
        } else if stills.count > 1 {
            let cols = (sizeClass == .regular && stills.count != 2 && stills.count != 4) ? 3 : 2
            let rowCount = (stills.count + cols - 1) / cols
            // Static VStack/HStack rows (at most 8 stills per reply): avoids SwiftUI's nested
            // LazyVGrid-in-VStack geometry bug that dropped visibility callbacks on iOS 27 Duo.
            VStack(alignment: item.kind == .user ? .trailing : .leading, spacing: 8) {
                ForEach(0..<rowCount, id: \.self) { row in
                    HStack(alignment: .top, spacing: 8) {
                        ForEach(0..<cols, id: \.self) { col in
                            let index = row * cols + col
                            if index < stills.count {
                                let file = stills[index]
                                RemoteImage(file: file, chat: chat, series: stills, seriesIndex: index, inGrid: true, isRecent: isRecent, onMarkUp: actions.markUp)
                                    .frame(maxWidth: .infinity, alignment: .top)
                            } else {
                                Color.clear.frame(maxWidth: .infinity)
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: item.kind == .user ? .trailing : .leading)
        }
        // Videos you sent, and files of any other type.
        if item.kind == .user {
            ForEach(item.attachments.filter { !$0.isImage && RemoteMedia.isMedia($0) && !MobileFileButton.shows($0) }) { file in
                RemoteMedia(file: file, chat: chat)
            }
            ForEach(item.attachments.filter(MobileFileButton.shows)) { file in
                MobileFileButton(file: file, chat: chat)
            }
        }
    }
}

/// Visibility rather than lazy-row creation controls image downloads.
struct ImageVisibility: ViewModifier {
    let report: (Bool) -> Void

    func body(content: Content) -> some View {
        #if DEBUG
        // Reproduce a missed viewport callback while exercising the real Download button.
        if ProcessInfo.processInfo.environment["CHATTERBOX_TEST_IMAGE_VISIBILITY"] == "missing" {
            content
        } else {
            tracked(content)
        }
        #else
        tracked(content)
        #endif
    }

    @ViewBuilder private func tracked(_ content: Content) -> some View {
        // The row's own position against the transcript's visible area: reported from the first
        // layout on, so an image already on screen when a chat opens (scrolled to the bottom)
        // loads without leaving and coming back. onScrollVisibilityChange alone missed that on
        // the Duo (iOS 27 beta); it stays as a second signal where it works.
        let measured = content.onGeometryChange(for: Bool?.self) { proxy in
            // Ignore empty zero-size layout passes so they never falsely mark a visible cell offscreen.
            guard proxy.size.width > 1, proxy.size.height > 1 else { return nil }
            guard let visible = proxy.bounds(of: .scrollView) else { return true }
            return visible.intersects(CGRect(origin: .zero, size: proxy.size))
        } action: { now in
            if let now { report(now) }
        }
        // Not "disappeared means off screen": coming back to a chat, iOS showed and removed
        // its rows in the same instant (Duo log, 2026-11-19), the picture was marked off screen
        // while it sat in view, and with its position unchanged nothing marked it back. Scrolled
        // away is the position check's to say; a row iOS really removes takes its load with it.
        if #available(iOS 18, *) {
            measured.onScrollVisibilityChange(threshold: 0.01) { if $0 { report(true) } }
        } else {
            measured
        }
    }
}

/// An image from the chat, fetched from the Mac at the size it shows here (and kept on this
/// phone); viewing, marking up or copying it gets the original. Hold it for those.
struct RemoteImage: View {
    let file: Companion.File
    let chat: UUID
    var series: [Companion.File] = []
    var seriesIndex: Int = 0
    var inGrid = false
    var isRecent = false
    let onMarkUp: (UIImage) -> Void
    @Environment(MobileStore.self) private var store
    @Environment(\.scenePhase) private var scenePhase
    /// iOS's own word on whether the app is in front (not scenePhase: see MobileAppState).
    private var app: MobileAppState { .shared }
    @State private var image: UIImage?
    @State private var original: UIImage?
    @State private var aspect: CGFloat?
    @State private var releaseTask: Task<Void, Never>?
    @State private var viewing = false
    @State private var commenting: MobileReviewRequest?
    @State private var failed = false
    @State private var visible = false
    /// Becomes true once ImageVisibility delivers a concrete measurement; prevents recent rows
    /// from stalling on a missed initial callback while still cancelling if scrolled offscreen.
    @State private var visibilityObserved = false
    @State private var retry = 0
    /// A download is under way, and how far it's got (bytes; `expected` 0 when not known yet).
    @State private var loading = false
    @State private var received: Int64 = 0
    @State private var expected: Int64 = 0
    @State private var activeLoad: UUID?
    /// A tapped download: requested until it finishes or fails. It runs as its own task
    /// (`manual`), which no viewport callback, refresh or row "disappearing" can cancel; only
    /// the app going to the background pauses it, and coming back restarts it.
    @State private var requested = false
    @State private var manual: Task<Void, Never>?
    /// A tapped download just failed: the automatic load doesn't try again right behind it.
    @State private var skipAutomatic = false
    @State private var loadedKey: String?
    private struct LoadRequest: Hashable {
        let key: String
        let eligible: Bool
        let retry: Int
        /// The address the phone uses now: when another request finds a better one (the
        /// home address is dead away from home), a load still waiting on the old one restarts.
        let host: String?
    }
    /// 320 points wide on a 3x screen for single inline images; 540px for 2-column grid cards.
    static let displayPixels = MobileSharedMedia.singleDisplayPixels
    static let gridDisplayPixels = MobileSharedMedia.gridDisplayPixels

    private var targetDisplayPixels: Int { inGrid ? Self.gridDisplayPixels : Self.displayPixels }

    /// Exact aspect ratio from Mac-supplied metadata (available before a single byte downloads) or decoded image.
    private var resolvedAspect: CGFloat? {
        if let aspect { return aspect }
        if let w = file.width, let h = file.height, w > 0, h > 0 { return CGFloat(w) / CGFloat(h) }
        return nil
    }

    /// The original, fetched the first time it's needed; the shown copy until then.
    private func full() async -> UIImage? {
        if let original { return original }
        original = try? await store.image(file, in: chat, maxPixels: nil)
        return original ?? image
    }

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .interpolation(image.prefersNearestNeighborScaling ? .none : .medium)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(maxWidth: inGrid ? .infinity : nil, maxHeight: inGrid ? 240 : nil)
                    .accessibilityLabel(file.name)
                    .accessibilityIdentifier("chat-image-\(file.id.uuidString.lowercased())")
                    .onTapGesture { viewing = true }
            } else {
                Group {
                    if let resolvedAspect {
                        RoundedRectangle(cornerRadius: 10).fill(Color(uiColor: .secondarySystemBackground))
                            .aspectRatio(resolvedAspect, contentMode: .fit)
                    } else {
                        RoundedRectangle(cornerRadius: 10).fill(Color(uiColor: .secondarySystemBackground))
                            .frame(height: inGrid ? 120 : 160)
                    }
                }
                .overlay {
                        if failed {
                            Button("Couldn't load \(file.name). Tap to retry.") { tapped("retry") }
                                .font(.caption).foregroundStyle(.secondary).padding(8)
                                .accessibilityIdentifier("retry-image-\(file.id.uuidString.lowercased())")
                        } else if loading {
                            // How far the download has got: a bar, the percent and the data.
                            VStack(spacing: 6) {
                                if expected > 0 {
                                    ProgressView(value: Double(min(received, expected)), total: Double(expected)).frame(maxWidth: 180)
                                } else {
                                    ProgressView()
                                }
                                Text(progressText).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                    .accessibilityIdentifier("image-progress-\(file.id.uuidString.lowercased())")
                                Button("Restart Download") { tapped("restart") }
                                    .font(.caption)
                                    .accessibilityIdentifier("restart-image-\(file.id.uuidString.lowercased())")
                            }
                            .padding(8)
                        } else if loadsAutomatically {
                            // Already eligible and starting automatically: never flash a manual Download pill.
                            ProgressView()
                        } else {
                            // Fallback only when automatic loading is genuinely paused/unavailable.
                            Button { tapped("download") } label: {
                                Label("Download \(file.name)", systemImage: "arrow.down.circle").font(.caption).lineLimit(2)
                            }
                            .buttonStyle(.bordered)
                            .padding(8)
                            .accessibilityIdentifier("download-image-\(file.id.uuidString.lowercased())")
                        }
                    }
            }
        }
        .frame(maxWidth: inGrid ? .infinity : 320)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .fullScreenCover(isPresented: $viewing) {
            if let shown = original ?? image {
                let items: [MobileReviewSeriesItem]? = series.count > 1 ? series.map { entry in
                    let cachedDisplay = store.imageCache.memoryImage(MobileImageCache.key(chat: chat, file: entry, size: String(targetDisplayPixels)))
                    let initial = entry.id == file.id ? shown : cachedDisplay
                    return MobileReviewSeriesItem(id: entry.id, name: entry.name, initialImage: initial) {
                        if let full = try? await store.image(entry, in: chat, maxPixels: nil) { return full }
                        return try? await store.image(entry, in: chat, maxPixels: targetDisplayPixels)
                    }
                } : nil
                ImageViewer(image: shown, name: file.name, series: items, seriesIndex: seriesIndex,
                            onMarkUp: onMarkUp,
                            onComment: { store.composer(for: chat).add($0) })
            }
        }
        // Mark Up and Comment from the context menu both open the unified MobileReviewView.
        .background {
            Color.clear.fullScreenCover(item: $commenting) { request in
                let activeImage: UIImage? = {
                    if case .image(let img, _) = request.source { return img }
                    return original ?? image
                }()
                MobileReviewView(
                    source: request.source,
                    extras: activeImage.map { MobileReviewExtras(image: $0) },
                    initialTool: request.initialTool
                ) { store.composer(for: chat).add($0) }
            }
        }
        .contextMenu {
            if image != nil {
                Button { viewing = true } label: { Label("View", systemImage: "arrow.up.left.and.arrow.down.right") }
                Button {
                    Task { if let full = await full() { commenting = MobileReviewRequest(source: .image(full, name: file.name), initialTool: .pen) } }
                } label: { Label("Mark Up", systemImage: "pencil.tip.crop.circle") }
                Button {
                    Task { if let full = await full() { commenting = MobileReviewRequest(source: .image(full, name: file.name), initialTool: .comment) } }
                } label: { Label("Comment", systemImage: "text.bubble") }
                Button { Task { if let full = await full() { UIPasteboard.general.image = full } } } label: { Label("Copy", systemImage: "doc.on.doc") }
            }
        }
        // The viewer opens on the shown copy and sharpens to the original when it arrives;
        // once closed, release the full-resolution bitmap so heavy chats don't pin it in RAM.
        .onChange(of: viewing) { _, open in
            if open { if series.count <= 1 { Task { _ = await full() } } } else { original = nil }
        }
        .onChange(of: commenting == nil) { _, closed in
            if closed { original = nil }
        }
        .modifier(ImageVisibility(report: { now in
            visibilityObserved = true
            if now != visible {
                MobileImageTrace.note(file.name, now ? "in view" : "out of view")
                skipAutomatic = false
            }
            visible = now
            if now {
                releaseTask?.cancel()
                releaseTask = nil
                if image == nil, loadedKey == imageKey, let cached = store.imageCache.memoryImage(imageKey) {
                    image = cached
                }
            } else {
                scheduleOffscreenRelease()
            }
        }))
        // Instant disk-cache hit on mount (e.g., pre-cached by Rich Push or in-app prefetch)
        // regardless of visibility callbacks.
        .task(id: imageKey) {
            guard image == nil else { return }
            if let cached = await store.imageCache.loadImage(imageKey) {
                if cached.size.height > 0 { aspect = cached.size.width / cached.size.height }
                image = cached
                loadedKey = imageKey
            }
        }
        // Automatic: while in view and the app is in front, unless a tapped download has it.
        .task(id: LoadRequest(key: imageKey, eligible: loadsAutomatically, retry: retry, host: store.connection?.hosts.first)) {
            await loadAutomatically()
        }
        // A tapped download pauses in the background and starts over on coming back; it also
        // starts over when the phone finds a better address for the Mac.
        .onChange(of: app.isBackground) { _, background in
            if background { manual?.cancel() } else { resumeManual("back in front") }
        }
        .onChange(of: app.isActive) { _, active in if active { resumeManual("active") } }
        .onChange(of: store.connection?.hosts.first) { resumeManual("address changed", restart: true) }
        .onAppear { MobileImageTrace.note(file.name, "appeared (\(image == nil ? "no picture" : "showing"))") }
        .onDisappear {
            releaseTask?.cancel()
            releaseTask = nil
            MobileImageTrace.note(file.name, "disappeared")
        }
    }

    /// After an image stays scrolled out of view for a few seconds, drop its @State bitmaps
    /// (keeping its aspect ratio and disk/RAM cache) so long image-heavy chats stay light.
    private func scheduleOffscreenRelease() {
        releaseTask?.cancel()
        guard image != nil || original != nil else { return }
        releaseTask = Task {
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled, !visible, !viewing, commenting == nil, !requested else { return }
            image = nil
            original = nil
        }
    }

    /// Download, Restart Download and Tap to retry: starts at once, whatever the viewport or
    /// app-state signals say, and always shows progress, the picture or an error.
    private func tapped(_ button: String) {
        MobileImageTrace.note(file.name, "tapped \(button) (visible \(visible), active \(app.isActive), background \(app.isBackground))")
        requested = true
        failed = false; loading = true; received = 0; expected = 0
        startManual()
    }

    private func startManual() {
        manual?.cancel()
        manual = Task { await fetch(manual: true) }
    }

    /// A tapped download that was paused (or, with `restart`, is still going) starts again.
    private func resumeManual(_ why: String, restart: Bool = false) {
        guard requested, image == nil, !app.isBackground else { return }
        guard restart || activeLoad == nil else { return }
        MobileImageTrace.note(file.name, "tapped download restarts: \(why)")
        startManual()
    }

    /// Automatic work follows viewport visibility and the app being in front. Recent rows
    /// at the bottom of a chat start immediately even before a visibility callback arrives,
    /// unless a DEBUG test explicitly simulates missing visibility.
    private var loadsAutomatically: Bool {
        let missingVisTest: Bool = {
            #if DEBUG
            return ProcessInfo.processInfo.environment["CHATTERBOX_TEST_IMAGE_VISIBILITY"] == "missing"
            #else
            return false
            #endif
        }()
        let inView = visible || (isRecent && !visibilityObserved && !missingVisTest)
        return inView && app.isActive && !requested
    }

    private var imageKey: String {
        MobileImageCache.key(chat: chat, file: file, size: String(targetDisplayPixels))
    }

    @MainActor private static let fileByteCountFormatter: ByteCountFormatter = {
        let f = ByteCountFormatter(); f.countStyle = .file; return f
    }()

    /// "42% · 120 KB of 290 KB", or just the data so far while the total isn't known.
    private var progressText: String {
        let size = Self.fileByteCountFormatter
        guard expected > 0 else { return received > 0 ? "\(size.string(fromByteCount: received)) downloaded" : "Starting\u{2026}" }
        let percent = Int((Double(min(received, expected)) / Double(expected) * 100).rounded())
        return "\(percent)% \u{00B7} \(size.string(fromByteCount: received)) of \(size.string(fromByteCount: expected))"
    }

    private func loadAutomatically() async {
        guard !Task.isCancelled else { return }
        resetIfChanged()
        guard loadsAutomatically else {
            if !requested, image == nil {
                MobileImageTrace.note(file.name, "waiting: visible \(visible), active \(app.isActive)")
            }
            return
        }
        if skipAutomatic { skipAutomatic = false; return }
        guard image == nil else { return }
        if let cached = await store.imageCache.loadImage(imageKey) {
            if cached.size.height > 0 { aspect = cached.size.width / cached.size.height }
            image = cached
            MobileImageTrace.note(file.name, "loaded (cache)")
            return
        }
        await fetch(manual: false)
    }

    /// A changed file (a render redone under the same name) drops the picture shown.
    private func resetIfChanged() {
        guard loadedKey != imageKey else { return }
        image = nil
        original = nil
        failed = false
        loadedKey = imageKey
    }

    /// One attempt, then two short retries for transient failures. An automatic load is
    /// cancelled with its view task (leaving view, the app leaving the front); a tapped one
    /// only by the background or its own restart.
    private func fetch(manual: Bool) async {
        guard !Task.isCancelled else { return }
        resetIfChanged()
        let loadID = UUID()
        activeLoad = loadID
        failed = false
        loading = true; received = 0; expected = 0
        defer {
            if activeLoad == loadID { loading = false; activeLoad = nil }
        }
        MobileImageTrace.note(file.name, "loading (\(manual ? "tapped" : "automatic"), host \(store.connection?.hosts.first ?? "none"))")
        for delay in [0.0, 0.75, 2.0] {
            do {
                try await Task.sleep(for: .seconds(delay))
                let fetched = try await store.image(file, in: chat, maxPixels: targetDisplayPixels) { got, total in
                    guard activeLoad == loadID else { return }
                    received = got; expected = total
                }
                try Task.checkCancellation()
                if let fetched {
                    if fetched.size.height > 0 { aspect = fetched.size.width / fetched.size.height }
                    image = fetched
                    if manual { requested = false }
                    MobileImageTrace.note(file.name, "loaded")
                    return
                }
                MobileImageTrace.note(file.name, "got data that isn't a picture")
            } catch {
                // Cancellation is ordinary (scrolling away, a restart), not a broken image.
                if Task.isCancelled { MobileImageTrace.note(file.name, "cancelled"); return }
                MobileImageTrace.note(file.name, "failed: \(error.localizedDescription.prefix(120))")
            }
        }
        guard activeLoad == loadID else { return }
        failed = true
        if manual { skipAutomatic = true; requested = false }
    }
}

/// The session's Brief, as on the Mac: the assignment, the tools to use, the key files.
struct MobileBriefEditor: View {
    @Binding var text: String
    let isSet: Bool
    let save: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextEditor(text: $text).frame(minHeight: 180).accessibilityIdentifier("brief-text")
                } footer: {
                    Text("Claude and Codex both get it, and keep it across an agent switch. It reaches the agent with your next message.")
                }
                if isSet {
                    Section { Button("Clear Brief", role: .destructive) { save(""); dismiss() } }
                }
            }
            .navigationTitle("Note").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Save") { save(text); dismiss() } }
            }
        }
        .presentationDetents([.medium, .large])
    }
}



/// Keeps the open Duo's rail showing this session's buttons while it's on screen: registered
/// on appearing and when the layout turns wide, taken away on leaving, and put back if the
/// rail ever loses them meanwhile.
struct RailHooks: ViewModifier {
    let chat: UUID
    let tab: String
    let wide: Bool
    let register: () -> Void
    @State private var shown = false

    func body(content: Content) -> some View {
        content
            .onAppear { shown = true; register() }
            .onChange(of: wide) { register() }
            .onDisappear { shown = false; MobileRail.shared.hide(chat, in: tab) }
            .onChange(of: MobileRail.shared.sessions[tab]?.chat) { _, now in if now == nil, shown { register() } }
    }
}

/// Observe just the transcript's scroll view. The composer, preview sheets and
/// the Duo's other panes keep their own gestures.
struct TranscriptBackSwipe: UIViewRepresentable {
    let scrollWork: ScrollWork
    let back: () -> Void

    func makeUIView(context: Context) -> Observer {
        let view = Observer()
        view.scrollWork = scrollWork
        return view
    }
    func updateUIView(_ view: Observer, context: Context) { view.back = back }

    final class Observer: UIView, UIGestureRecognizerDelegate {
        weak var scrollWork: ScrollWork?
        var back: (() -> Void)?
        private lazy var swipe: UIPanGestureRecognizer = {
            let pan = UIPanGestureRecognizer(target: self, action: #selector(didPan))
            pan.maximumNumberOfTouches = 1
            pan.cancelsTouchesInView = false
            pan.delegate = self
            return pan
        }()

        override func didMoveToWindow() {
            super.didMoveToWindow()
            isUserInteractionEnabled = false
            swipe.view?.removeGestureRecognizer(swipe)
            guard window != nil else { return }
            var parent = superview
            while let view = parent {
                if let scroll = view as? UIScrollView {
                    scrollWork?.scrollView = scroll
                    scroll.addGestureRecognizer(swipe)
                    break
                }
                parent = view.superview
            }
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            // Leave nested scrollers (tables, code, media), controls and text selection alone.
            var hit = touch.view
            while let view = hit, view !== gestureRecognizer.view {
                if let text = view as? UITextView {
                    if text.isEditable || text.selectedRange.length > 0 { return false }
                } else if view is UIScrollView || view is UIControl { return false }
                hit = view.superview
            }
            return true
        }

        override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            let direction = swipe.velocity(in: swipe.view)
            return direction.x > abs(direction.y) * 1.8
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

        @objc private func didPan(_ pan: UIPanGestureRecognizer) {
            guard pan.state == .ended, let scroll = pan.view else { return }
            let distance = pan.translation(in: scroll)
            let threshold = min(110, max(64, scroll.bounds.width * 0.2))
            guard distance.x >= threshold, distance.x > abs(distance.y) * 1.8 else { return }
            back?()
        }
    }
}

/// A swipe that starts at the right edge and moves left runs `open` (the session's sidebar).
/// A thin strip along the edge takes it, so taps and scrolling elsewhere are untouched.
struct RightEdgeOpens: ViewModifier {
    let enabled: Bool
    let open: () -> Void

    func body(content: Content) -> some View {
        content.overlay(alignment: .trailing) {
            if enabled {
                Color.clear
                    .frame(width: 18)
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 12).onEnded { drag in
                        if drag.translation.width < -50, abs(drag.translation.height) < 80 { open() }
                    })
                    .accessibilityHidden(true)
            }
        }
    }
}
