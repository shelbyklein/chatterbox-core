import AppKit
import SwiftUI

/// Renders one transcript row. Commentary is deliberately quiet so the final reply stands out.
struct ItemView: View {
    let item: DisplayItem
    /// True for the row the agent is working on right now.
    var isActive = false
    /// For user messages: the agent it went to, which picks the bubble color.
    var agent: Backend = .claude
    var onApproval: (UUID, DisplayItem.ApprovalState) -> Void = { _, _ in }
    var onAnswer: (UUID, [String: [String]]?) -> Void = { _, _ in }
    var onSendNow: (UUID) -> Void = { _ in }
    var onEditItem: ((UUID, String) -> Void)? = nil
    @Environment(\.readerStyle) private var style
    @Environment(\.bubbleTint) private var bubbleTint
    @Environment(\.chatFolder) private var chatFolder
    @Environment(\.openChat) private var openChat
    @Environment(\.replyActionResolver) private var replyActionResolver

    var body: some View {
        Group {
        switch item.kind {
        case .user: userBubble
        case .assistant: assistantText
        case .thought: ThoughtView(text: item.text, isActive: isActive)
        case .tool: toolRow
        case .plan: PlanCard(steps: item.planSteps)
        case .notice: noticeRow
        case .approval: ApprovalCard(item: item) { onApproval(item.id, $0) }
        case .image: GeneratedImages(item: item)
        case .shell: ShellBlock(item: item)
        case .questions: QuestionCard(item: item, agent: agent) { onAnswer(item.id, $0) }
        }
        }
        .modifier(MessageTimestampHelp(item: item))
    }

    @ViewBuilder
    private var userBubble: some View {
        if item.automatic == true, let quest = item.sidequest {
            // A sidequest's answer, sent back: its label, and a way to open the sidequest.
            Button { openChat.open(quest) } label: {
                Label(item.detail ?? "Back from a sidequest", systemImage: "point.topleft.down.to.point.bottomright.curvepath")
                    .font(.caption)
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(Capsule().fill(Color.accentColor.opacity(0.12)))
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 4)
            .help("Open the sidequest")
        } else if item.automatic == true {
            // A message Chatterbox sent on its own: its label, not the instructions behind it.
            Label(item.detail ?? "Sent automatically", systemImage: "clock.arrow.circlepath")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 4)
                .help(item.text)
        } else {
            typedBubble
        }
    }

    private var typedBubble: some View {
        VStack(alignment: .trailing, spacing: 3) {
            if item.queued == true {
                HStack(spacing: 8) {
                    Label("Queued", systemImage: "clock")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .help("Sent while the agent is working. It joins the reply at the agent's next step.")
                    Button("Send Now") { onSendNow(item.id) }
                        .buttonStyle(.link)
                        .font(.caption2.weight(.semibold))
                        .help("Stop what the agent is doing and take this message now (\u{2318}\u{21A9} when sending)")
                }
            } else if item.steered {
                Label("Sent while working", systemImage: "arrow.turn.down.right")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            if let attachments = item.attachments, !attachments.isEmpty {
                SentAttachments(attachments: attachments)
            }
            if !item.text.isEmpty {
                Text(item.text)
                    .font(style.body)
                    .lineSpacing(style.lineSpacing)
                    .textSelection(.enabled)
                    .padding(.horizontal, 13)
                    .padding(.vertical, 9)
                    .background(RoundedRectangle(cornerRadius: 14).fill((bubbleTint ?? style.color(for: agent)).opacity(style.bubbleStrength)))
                    .contextMenu { Button("Copy Message") { MessageClipboard.copy(item.text) }; PinMenuItem(item: item) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.leading, 80)
        .padding(.top, 6)
    }

    @ViewBuilder
    private var assistantText: some View {
        if item.phase == .commentary {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Circle().frame(width: 4, height: 4).foregroundStyle(.tertiary)
                Text(MarkdownText.inline(item.text, style: style, paths: PathLinks.context(for: item.text, folder: chatFolder)))
                    .font(style.secondary)
                    .lineSpacing(style.lineSpacing)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        } else {
            VStack(alignment: .leading, spacing: 6) {
                MarkdownText(text: item.text, isStreaming: item.phase == .streaming)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    // Its ```actions and ```a2ui cards: live only while it's the newest reply.
                    .environment(\.replyActions, ReplyActions.containsInteractiveBlock(item.text) ? replyActionResolver?.context(for: item.id) : nil)
                    .environment(\.onEditDraft, (item.phase == .final ? onEditItem : nil).map { edit in
                        { draftIndex, newDraft in
                            if let updated = DraftCard.replacingDraft(at: draftIndex, in: item.text, with: newDraft) {
                                edit(item.id, updated)
                            }
                        }
                    })
                // Animations the reply points to (made with a command, say), playing.
                if item.phase == .final {
                    let resolved = TranscriptImages.resolvedReplyMedia(for: item, folder: chatFolder)
                    ForEach(resolved.referencedMedia, id: \.self) { url in
                        if let kind = MediaKind.of(url) { MediaPreview(url: url, kind: kind).frame(maxWidth: 640, alignment: .leading) }
                    }
                    ReplyImages(urls: resolved.referencedImages)
                    // What the turn made that the reply didn't name (TurnOutputs).
                    if !resolved.madeImages.isEmpty || !resolved.madeMedia.isEmpty || !resolved.madeDocuments.isEmpty {
                        MadeThisTurn(images: resolved.madeImages, media: resolved.madeMedia, documents: resolved.madeDocuments)
                    }
                }
                if item.phase == .final {
                    HStack(spacing: 12) {
                        if let seconds = item.workedSeconds {
                            Label("Worked for \(ChatSession.durationText(seconds))", systemImage: "clock")
                        }
                        CopyMessageButton(text: item.text)
                        ReadAloudButton(id: item.id, text: item.text)
                        PinMessageButton(item: item)
                    }
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                }
            }
            // Text selection stops at each paragraph, so the whole reply copies from here.
            .contextMenu {
                Button("Copy Message") { MessageClipboard.copy(item.text) }
                Button("Copy as Plain Text") { MessageClipboard.copy(MessageClipboard.plain(item.text)) }
                if item.phase == .final { PinMenuItem(item: item) }
            }
        }
    }

    private var toolRow: some View {
        HStack(spacing: 7) {
            Group {
                switch item.toolState {
                case .running: ProgressView().controlSize(.small)
                case .done:
                    Image(systemName: "checkmark.circle").foregroundStyle(.green)
                        .transition(.scale(scale: 0.5).combined(with: .opacity))
                case .failed:
                    Image(systemName: "exclamationmark.circle").foregroundStyle(.orange)
                        .transition(.scale(scale: 0.5).combined(with: .opacity))
                }
            }
            .frame(width: 16)
            Text(item.text)
                .lineLimit(1)
                .truncationMode(.middle)
                .shimmering(item.toolState == .running)
        }
        .font(style.secondary)
        .foregroundStyle(.secondary)
        .animation(.spring(response: 0.3, dampingFraction: 0.6), value: item.toolState)
    }

    @ViewBuilder
    private var noticeRow: some View {
        if item.isContextEdit {
            ContextEditCard(text: item.text)
        } else if NoticeReport.isRich(item.text) {
            NoticeReportCard(
                text: item.text,
                sidequest: item.sidequest,
                replyActions: ReplyActions.containsInteractiveBlock(item.text) ? replyActionResolver?.context(for: item.id) : nil,
                openSidequest: item.sidequest.map { id in { openChat.open(id) } }
            )
            .padding(.vertical, 4)
        } else if let quest = item.sidequest {
            HStack(spacing: 10) {
                Rectangle().fill(Color.primary.opacity(0.08)).frame(height: 0.5)
                Button { openChat.open(quest) } label: {
                    Label(item.text, systemImage: "point.topleft.down.to.point.bottomright.curvepath")
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .font(.caption)
                .foregroundStyle(.secondary)
                .layoutPriority(1)
                .help("Open the sidequest")
                Rectangle().fill(Color.primary.opacity(0.08)).frame(height: 0.5)
            }
            .padding(.vertical, 4)
        } else {
            HStack(spacing: 10) {
                Rectangle().fill(Color.primary.opacity(0.08)).frame(height: 0.5)
                Text(item.text)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .layoutPriority(1)
                Rectangle().fill(Color.primary.opacity(0.08)).frame(height: 0.5)
            }
            .padding(.vertical, 4)
        }
    }
}

/// Splits a rich `.notice` (e.g. "Automation · Check now: ...") into a quiet header label and Markdown body.
private enum NoticeReport {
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

/// Subtle, low-contrast report card for background automation/watcher updates inside a chat transcript.
private struct NoticeReportCard: View {
    let text: String
    let sidequest: UUID?
    let replyActions: ReplyActionContext?
    let openSidequest: (() -> Void)?
    @State private var collapsed = false

    private var parsed: (title: String, body: String, preview: String) { NoticeReport.split(text) }
    private var iconName: String {
        let lower = parsed.title.lowercased()
        if lower.contains("automation") || lower.contains("check now") { return "clock.arrow.circlepath" }
        if sidequest != nil { return "point.topleft.down.to.point.bottomright.curvepath" }
        return "sparkles"
    }

    var body: some View {
        let parts = parsed
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: iconName)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                Text(parts.title)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 8)
                if let openSidequest {
                    Button(action: openSidequest) {
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.tertiary)
                            .frame(width: 20, height: 20)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Open background run")
                }
                Button {
                    withAnimation(.easeOut(duration: 0.16)) { collapsed.toggle() }
                } label: {
                    Image(systemName: collapsed ? "chevron.down" : "chevron.up")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(collapsed ? "Expand report" : "Collapse report")
                .accessibilityLabel(collapsed ? "Expand report" : "Collapse report")
            }

            if collapsed {
                Text(parts.preview)
                    .font(.callout)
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
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.primary.opacity(0.035)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.primary.opacity(0.08), lineWidth: 1))
        .contextMenu {
            Button("Copy Report") { MessageClipboard.copy(parts.body) }
            Button("Copy as Plain Text") { MessageClipboard.copy(MessageClipboard.plain(parts.body)) }
        }
    }
}

private struct MessageTimestampHelp: ViewModifier {
    let item: DisplayItem
    @ViewBuilder func body(content: Content) -> some View {
        if item.kind == .user || item.kind == .assistant {
            content.help(item.timestamp?.formatted(date: .abbreviated, time: .standard) ?? "Time unavailable for this older message")
        } else {
            content
        }
    }
}

/// The one approval card, on the Desk and in the session, as on the phone: its kind, where it
/// is (place › session), what it asks, the exact command in monospace (one line cut in the
/// middle; click it for all of it), then Allow (filled, the accent), Allow for Session, and
/// Deny (red). A plan: Start Building, Start and Accept Edits, Keep Planning. The surface
/// around it is the caller's.
struct ApprovalPanel: View {
    /// "USA Archery › Deploy the site"; nil leaves it out.
    var context: String?
    let ask: String
    /// The command or files; nil for a plan.
    var command: String?
    var isPlan = false
    /// An Agent scope-change approval (mandatory single Allow / Deny).
    var isScope = false
    var allowForSessionOption = true
    /// A plan's text, to read before building (the session's card).
    var plan: String?
    var pending = true
    /// For tests: where each part is ("allow", "allowSession", "deny", "command").
    var frame: (String, CGRect) -> Void = { _, _ in }
    let decide: (DisplayItem.ApprovalState) -> Void
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(isScope ? "Scope Change" : isPlan ? "Plan" : "Permission",
                  systemImage: isScope ? "square.stack" : isPlan ? "list.bullet.clipboard" : "hand.raised.fill")
                .font(.caption.weight(.semibold))
                .foregroundStyle(pending ? Color.attention : Color.metadata)
            if let context {
                Text(context).font(.headline).lineLimit(2)
            }
            Text(ask).font(.callout).fixedSize(horizontal: false, vertical: true)
            if let command, !command.isEmpty { commandBlock(command) }
            if let plan, !plan.isEmpty {
                ScrollView {
                    MarkdownText(text: plan)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 320)
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 6).fill(.quaternary.opacity(0.6)))
            }
            if pending {
                if allowForSessionOption {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) { allow; allowForSession; deny }
                        VStack(alignment: .leading, spacing: 6) { HStack(spacing: 8) { allow; allowForSession }; deny }
                    }
                    .padding(.top, 2)
                } else {
                    HStack(spacing: 8) { allow; deny }
                        .padding(.top, 2)
                }
            }
        }
    }

    /// The command: one line, cut in the middle so both ends show; a click shows all of it.
    private func commandBlock(_ command: String) -> some View {
        let long = command.count > 48 || command.contains("\n")
        return HStack(alignment: .top, spacing: 6) {
            Group {
                if expanded {
                    Text(command).lineLimit(nil).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                } else {
                    Text(command.split(whereSeparator: \.isNewline).joined(separator: " \u{23CE} ")).lineLimit(1).truncationMode(.middle)
                }
            }
            .font(.system(.callout, design: .monospaced))
            .frame(maxWidth: .infinity, alignment: .leading)
            if long {
                Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.caption.weight(.semibold)).foregroundStyle(Color.metadata)
                    .padding(.top, 3)
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 6).fill(.quaternary.opacity(0.6)))
        .contentShape(Rectangle())
        .onTapGesture { if long { withAnimation(.easeOut(duration: 0.15)) { expanded.toggle() } } }
        .help(long ? (expanded ? "Click to show one line" : "Click to show the whole command") : command)
        .contextMenu { Button("Copy Command") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(command, forType: .string) } }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Command: \(command)")
        .accessibilityAddTraits(long ? .isButton : [])
        .accessibilityAction { if long { expanded.toggle() } }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame("command", $0) }
    }

    private var allow: some View {
        Button(isPlan ? "Start Building" : "Allow") { decide(.approved) }
            .buttonStyle(.accent)
            .help(isPlan ? "Start building, asking before edits" : "Allow it this once")
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame("allow", $0) }
    }
    private var allowForSession: some View {
        Button(isPlan ? "Start and Accept Edits" : "Allow for Session") { decide(.approvedForSession) }
            .help(isPlan ? "Start building, accepting edits without asking" : "Allow it, and ones like it, for the rest of this session")
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame("allowSession", $0) }
    }
    /// Secondary, in red: it's the other answer, not a warning.
    private var deny: some View {
        Button(role: .destructive) { decide(.denied) } label: { Text(isPlan ? "Keep Planning" : "Deny").foregroundStyle(.red) }
            .help(isPlan ? "Keep planning" : "Don't allow it")
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame("deny", $0) }
    }
}

private struct ApprovalCard: View {
    let item: DisplayItem
    let decide: (DisplayItem.ApprovalState) -> Void
    @Environment(\.cardFillsWidth) private var fillsWidth
    @Environment(\.approvalContext) private var context

    private var isPlan: Bool { item.approvalStyle == .plan }
    private var isScope: Bool { item.approvalStyle == .scope }
    private var pending: Bool { (item.approvalState ?? .expired) == .pending }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ApprovalPanel(context: context, ask: item.text, command: isPlan ? nil : item.detail, isPlan: isPlan,
                          isScope: isScope, allowForSessionOption: !isScope,
                          plan: isPlan ? item.detail : nil, pending: pending, decide: decide)
            switch item.approvalState ?? .expired {
            case .pending:
                EmptyView()
            case .approved:
                outcome(isPlan ? "Building, asking before edits" : "Allowed", "checkmark.circle", .green)
            case .approvedForSession:
                outcome(isPlan ? "Building, accepting edits" : "Allowed for this session", "checkmark.circle", .green)
            case .denied:
                outcome(isPlan ? "Kept planning" : "Denied", "xmark.circle", .orange)
            case .expired:
                outcome("No longer needed", "clock", .secondary)
            }
        }
        .padding(12)
        .frame(maxWidth: fillsWidth ? .infinity : 520, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.attention.opacity(pending ? 0.07 : 0)))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.attention.opacity(pending ? 0.75 : 0.2), lineWidth: pending ? 1.5 : 1))
    }

    private func outcome(_ text: String, _ icon: String, _ color: Color) -> some View {
        Label(text, systemImage: icon)
            .font(.caption)
            .foregroundStyle(color)
    }
}

private struct ThoughtView: View {
    let text: String
    var isActive = false
    @State private var expanded = false

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            Text(text)
                .font(.callout)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .padding(.top, 4)
        } label: {
            Label(isActive ? "Thinking\u{2026}" : "Thought", systemImage: "sparkle")
                .font(.callout)
                .foregroundStyle(.secondary)
                .shimmering(isActive)
        }
    }
}

private struct PlanCard: View {
    let steps: [PlanStep]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Plan")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            ForEach(Array(steps.enumerated()), id: \.offset) { _, step in
                HStack(spacing: 8) {
                    icon(for: step.status)
                    Text(step.step)
                        .strikethrough(step.status == "completed", color: .secondary)
                        .foregroundStyle(step.status == "completed" ? .secondary : .primary)
                        .fontWeight(step.status == "in_progress" ? .medium : .regular)
                }
                .font(.callout)
            }
        }
        .padding(12)
        .frame(maxWidth: 420, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(.quaternary.opacity(0.5)))
        .animation(.easeInOut(duration: 0.2), value: steps)
    }

    @ViewBuilder
    private func icon(for status: String) -> some View {
        switch status {
        case "completed": Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case "in_progress": Image(systemName: "circle.dotted.circle").foregroundStyle(Color.highlight)
        default: Image(systemName: "circle").foregroundStyle(.tertiary)
        }
    }
}

/// Attachments on a sent message: images as previews, other files as chips. Click to open.
/// Copies a whole message. Selecting text only reaches across one paragraph, since each is
/// its own block.
enum MessageClipboard {
    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// Markdown without its marks: what the reply reads as.
    static func plain(_ markdown: String) -> String {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return markdown.split(separator: "\n", omittingEmptySubsequences: false).map { line in
            var text = String(line)
            if let range = text.range(of: #"^\s*#{1,6}\s+"#, options: .regularExpression) { text.removeSubrange(range) }
            if let range = text.range(of: #"^\s*[-*+]\s+"#, options: .regularExpression) { text.replaceSubrange(range, with: "• ") }
            return (try? AttributedString(markdown: text, options: options)).map { String($0.characters) } ?? text
        }.joined(separator: "\n")
    }
}

/// "Copy" under a reply, which says "Copied" for a moment.
private struct CopyMessageButton: View {
    let text: String
    @State private var copied = false

    var body: some View {
        Button {
            MessageClipboard.copy(text)
            copied = true
            Task { try? await Task.sleep(for: .seconds(1.5)); copied = false }
        } label: {
            Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
        }
        .buttonStyle(.plain)
        .help("Copy the whole reply")
    }
}

/// An image an agent made, shown in the reply. Click to open it for review.
private struct GeneratedImages: View {
    let item: DisplayItem
    @Environment(\.reviewImage) private var review

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(item.attachments ?? []) { image in
                if ["html", "htm", "svg"].contains(image.url.pathExtension.lowercased()) {
                    HTMLPreview(source: .file(image.url))
                } else if let media = MediaKind.of(image.url) {
                    MediaPreview(url: image.url, kind: media)
                } else {
                    picture(image)
                }
            }
            if !item.text.isEmpty {
                Text(item.text).font(.caption).foregroundStyle(.secondary).lineLimit(3).textSelection(.enabled)
            }
        }
    }

    private func picture(_ image: Attachment) -> some View {
                Button { review.open(image) } label: {
                    AttachmentThumbnail(attachment: image, size: 360)
                }
                .buttonStyle(.plain)
                .help("Click to view larger and mark up")
                .overlay(alignment: .bottomTrailing) {
                    HStack(spacing: 6) {
                        CopyImageButton(url: image.url)
                        Button { review.open(image) } label: {
                            Label("Annotate", systemImage: "pencil.tip").imageOverlayPill()
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(8)
                }
                .contextMenu {
                    Button("Annotate Image…") { review.open(image) }
                    Button("Copy Image") { ImageClipboard.copy(image.url) }
                    Button("Open in Preview") { NSWorkspace.shared.open(image.url) }
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([image.url]) }
                }
    }
}

/// Puts an image on the clipboard, ready to paste into another app.
enum ImageClipboard {
    @discardableResult
    static func copy(_ url: URL) -> Bool {
        guard let image = NSImage(contentsOf: url) else { return false }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        // PNG as well as the default TIFF, which some apps (and the web) paste more reliably.
        var ok = pasteboard.writeObjects([image])
        if let tiff = image.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
            ok = pasteboard.setData(png, forType: .png) || ok
        }
        return ok
    }
}

/// "Copy" on an image, which says "Copied" for a moment.
struct CopyImageButton: View {
    let url: URL
    var overlayPill = true
    @State private var copied = false

    var body: some View {
        Button {
            guard ImageClipboard.copy(url) else { return NSSound.beep() }
            copied = true
            Task { try? await Task.sleep(for: .seconds(1.5)); copied = false }
        } label: {
            Group {
                if overlayPill {
                    Label(copied ? "Copied" : "Copy image", systemImage: copied ? "checkmark" : "photo.on.rectangle").imageOverlayPill()
                } else {
                    Label(copied ? "Copied" : "Copy image", systemImage: copied ? "checkmark" : "photo.on.rectangle")
                }
            }
        }
        .buttonStyle(.plain)
        .help("Copy the image to the clipboard")
    }
}

private extension View {
    /// The small frosted pill that sits on an image.
    func imageOverlayPill() -> some View {
        font(.caption.weight(.medium))
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(.ultraThinMaterial, in: Capsule())
    }
}

struct SentAttachments: View {
    let attachments: [Attachment]
    @Environment(\.openURL) private var openURL
    @Environment(\.reviewImage) private var review

    var body: some View {
        // GIFs and videos play; other images are thumbnails; the rest are file chips.
        let media = attachments.filter { MediaKind.of($0.url) != nil }
        let images = attachments.filter { $0.kind == .image && MediaKind.of($0.url) == nil }
        let files = attachments.filter { $0.kind != .image && MediaKind.of($0.url) == nil }
        VStack(alignment: .trailing, spacing: 6) {
            ForEach(media) { file in
                if let kind = MediaKind.of(file.url) {
                    MediaPreview(url: file.url, kind: kind).frame(maxWidth: 420)
                }
            }
            if !images.isEmpty {
                HStack(spacing: 6) {
                    ForEach(images) { image in
                        Button { review.open(image) } label: {
                            AttachmentThumbnail(attachment: image, size: images.count == 1 ? 240 : 120)
                        }
                        .buttonStyle(.plain)
                        .help(image.name)
                        .contextMenu {
                            Button("Annotate Image…") { review.open(image) }
                            Button("Copy Image") { ImageClipboard.copy(image.url) }
                            Button("Open in Preview") { NSWorkspace.shared.open(image.url) }
                            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([image.url]) }
                        }
                    }
                }
            }
            ForEach(files) { file in
                Button { openURL(file.url) } label: {
                    HStack(spacing: 6) {
                        AttachmentThumbnail(attachment: file, size: 22)
                        Text(file.name).lineLimit(1).truncationMode(.middle)
                    }
                    .font(.callout)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(RoundedRectangle(cornerRadius: 10).fill(.quaternary.opacity(0.7)))
                }
                .buttonStyle(.plain)
                .help("Open \(file.name)")
                .contextMenu {
                    if file.isPDF { Button("Comment on PDF…") { review.open(file) } }
                    Button("Open") { openURL(file.url) }
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([file.url]) }
                }
            }
        }
    }
}

/// A square preview of an image attachment, or the file's icon for anything else.
struct AttachmentThumbnail: View {
    let attachment: Attachment
    let size: CGFloat
    @State private var image: NSImage?
    /// The picture's shape, from its metadata, held by the placeholder while it loads.
    @State private var aspect: CGFloat?

    init(attachment: Attachment, size: CGFloat) {
        self.attachment = attachment
        self.size = size
        _image = State(initialValue: attachment.kind == .image ? TranscriptImages.cachedThumbnail(attachment.url, maxPixels: Self.pixels(size)) : nil)
    }

    /// Thumbnails are made at twice the drawn size, for retina screens.
    private static func pixels(_ size: CGFloat) -> Int { max(64, Int(size * 2)) }

    var body: some View {
        Group {
            if attachment.kind == .image, image == nil {
                RoundedRectangle(cornerRadius: size > 60 ? 10 : 5).fill(.quaternary.opacity(0.5))
                    .aspectRatio(size > 60 ? (aspect ?? 4 / 3) : 1, contentMode: .fit)
                    .frame(maxWidth: size, maxHeight: size)
                    .frame(width: size > 60 ? nil : size, height: size > 60 ? nil : size)
            } else if attachment.kind == .image, let image {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: size > 60 ? .fit : .fill)
                    .frame(maxWidth: size, maxHeight: size)
                    .frame(width: size > 60 ? nil : size, height: size > 60 ? nil : size)
                    .clipShape(RoundedRectangle(cornerRadius: size > 60 ? 10 : 5))
            } else {
                Image(nsImage: NSWorkspace.shared.icon(forFile: attachment.path))
                    .resizable()
                    .frame(width: size, height: size)
            }
        }
        .task(id: attachment.path) {
            guard attachment.kind == .image, image == nil else { return }
            let url = attachment.url
            if let size = await TranscriptImages.loadSize(of: url), size.height > 0 { aspect = size.width / size.height }
            image = await TranscriptImages.thumbnail(url, maxPixels: Self.pixels(size))
        }
    }
}

/// A soft highlight that sweeps across text while the agent is working on it.
/// Core Animation runs the sweep, so SwiftUI does no work per frame. Off with Reduce Motion.
private struct Shimmer: ViewModifier {
    var active: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        if active && !reduceMotion {
            content.overlay { SheenView().mask(content).allowsHitTesting(false) }
        } else {
            content
        }
    }
}

/// A bright band sliding left to right, forever, drawn by a CAGradientLayer.
private struct SheenView: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { SheenNSView() }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

private final class SheenNSView: NSView {
    private let gradient = CAGradientLayer()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        gradient.startPoint = CGPoint(x: 0, y: 0.5)
        gradient.endPoint = CGPoint(x: 1, y: 0.5)
        gradient.colors = [NSColor.clear.cgColor, NSColor.white.withAlphaComponent(0.55).cgColor, NSColor.clear.cgColor]
        gradient.locations = [-0.4, -0.2, 0]
        layer?.addSublayer(gradient)

        let sweep = CABasicAnimation(keyPath: "locations")
        sweep.fromValue = [-0.4, -0.2, 0]
        sweep.toValue = [1, 1.2, 1.4]
        sweep.duration = 1.6
        sweep.repeatCount = .infinity
        gradient.add(sweep, forKey: "sweep")
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        gradient.frame = bounds
    }
}

extension View {
    func shimmering(_ active: Bool) -> some View { modifier(Shimmer(active: active)) }
}

/// Questions from the agent, one at a time: pick options or type an answer, then submit.
/// Once answered it shows a short summary of what you chose.
private struct QuestionCard: View {
    let item: DisplayItem
    /// The agent that asked, which picks the color of your answers' bubble.
    let agent: Backend
    let submit: ([String: [String]]?) -> Void
    @Environment(\.cardFillsWidth) private var fillsWidth
    @Environment(\.readerStyle) private var style
    @Environment(\.bubbleTint) private var bubbleTint

    @Environment(\.replyActionResolver) private var resolver
    private var delivery: Companion.AsyncQuestionState? { item.asyncQuestion?.state }
    @State private var index = 0
    @State private var picks: [String: Set<String>]
    @State private var other: [String: String]
    @FocusState private var otherFocused: Bool

    private var questions: [AgentQuestion] { item.questions ?? [] }

    init(item: DisplayItem, agent: Backend, submit: @escaping ([String: [String]]?) -> Void) {
        self.item = item
        self.agent = agent
        self.submit = submit
        _picks = State(initialValue: [:])
        _other = State(initialValue: [:])
    }

    var body: some View {
        if (delivery?.acceptsInput ?? (item.approvalState == .pending)), questions.indices.contains(index) {
            asking(questions[index])
                .padding(14)
                .frame(maxWidth: fillsWidth ? .infinity : 560, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 12).fill(Color.highlight.opacity(0.07)))
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.highlight.opacity(0.5)))
        } else {
            answered
        }
    }

    private func asking(_ question: AgentQuestion) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label(delivery?.label ?? (question.header.isEmpty ? "Question" : question.header), systemImage: "questionmark.bubble")
                    .font(.caption.weight(.semibold)).foregroundStyle(Color.highlight)
                Spacer()
                if questions.count > 1 {
                    Text("\(index + 1) of \(questions.count)").font(.caption).foregroundStyle(.secondary)
                }
            }
            Text(question.question).font(.body.weight(.medium)).fixedSize(horizontal: false, vertical: true)
            if question.multiSelect {
                Text("Choose any that apply").font(.caption).foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(question.options.enumerated()), id: \.offset) { number, option in
                    optionRow(option, number: number + 1, question: question)
                }
            }

            Group {
                if question.isSecret {
                    SecureField("Type your answer", text: binding(for: question))
                } else {
                    TextField(delivery != nil ? "Write your own answer…" : (question.options.isEmpty ? "Type your answer" : "Other\u{2026}"), text: binding(for: question), axis: .vertical)
                        .lineLimit(1...4)
                }
            }
            .textFieldStyle(.roundedBorder)
            .focused($otherFocused)
            .onSubmit { if delivery == nil { advance() } }

            HStack {
                Button(delivery == nil ? "Skip" : "Dismiss") { submit(nil) }
                Spacer()
                if index > 0 { Button("Back") { index -= 1 } }
                Button(primaryTitle, action: advance)
                    .keyboardShortcut(delivery == nil ? KeyboardShortcut(.return, modifiers: .command) : nil)
                    .buttonStyle(HighlightButtonStyle())
                    .disabled(answer(for: question).isEmpty)
            }
            .controlSize(.small)
        }
        .id(question.id)
    }

    private func optionRow(_ option: AgentQuestion.Option, number: Int, question: AgentQuestion) -> some View {
        let selected = picks[question.id, default: []].contains(option.label)
        return Button {
            var set = picks[question.id, default: []]
            if question.multiSelect {
                if selected { set.remove(option.label) } else { set.insert(option.label) }
            } else {
                set = selected ? [] : [option.label]
            }
            // Selecting only marks the choice; Next or Submit sends it.
            picks[question.id] = set
            if delivery != nil && !set.isEmpty { other[question.id] = "" }
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: question.multiSelect ? (selected ? "checkmark.square.fill" : "square") : (selected ? "largecircle.fill.circle" : "circle"))
                    .foregroundStyle(selected ? Color.highlight : .secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text(option.label)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                    if !option.detail.isEmpty, option.detail != option.label {
                        Text(option.detail).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 8)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 7).fill(selected ? Color.highlight.opacity(0.14) : Color.primary.opacity(0.04)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// Your answers, styled and placed like your own messages: right-aligned, in the bubble
    /// color of the agent that asked.
    private var answered: some View {
        VStack(alignment: .trailing, spacing: 3) {
            Label(delivery?.label ?? (item.approvalState == .approved ? "Answered" : item.approvalState == .denied ? "Skipped" : "No longer needed"),
                  systemImage: delivery == .answered || item.approvalState == .approved ? "checkmark.circle" : "questionmark.bubble")
                .font(.caption2)
                .foregroundStyle(.secondary)
            if delivery == .uncertain {
                HStack {
                    Button("Check delivery") { submit([:]) }
                    Button("Dismiss") { submit(nil) }
                }
            }
            VStack(alignment: .leading, spacing: 8) {
                ForEach(questions) { question in
                    VStack(alignment: .leading, spacing: 1) {
                        Text(question.question).font(style.secondary).foregroundStyle(.secondary)
                        if let answer = item.answers?[question.id] {
                            Text(question.isSecret ? "\u{2022}\u{2022}\u{2022}\u{2022}" : answer.joined(separator: ", "))
                                .font(style.body.weight(.medium))
                        }
                    }
                }
            }
            .lineSpacing(style.lineSpacing)
            .textSelection(.enabled)
            .padding(.horizontal, 13)
            .padding(.vertical, 9)
            .background(RoundedRectangle(cornerRadius: 14).fill((bubbleTint ?? style.color(for: agent)).opacity(style.bubbleStrength)))
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.leading, 80)
        .padding(.top, 6)
    }

    private func binding(for question: AgentQuestion) -> Binding<String> {
        Binding(get: { other[question.id] ?? "" }, set: {
            other[question.id] = $0
            if delivery != nil && !$0.isEmpty { picks[question.id] = [] }
        })
    }

    /// Picked options, plus anything typed.
    private func answer(for question: AgentQuestion) -> [String] {
        let chosen = question.options.map(\.label).filter { picks[question.id, default: []].contains($0) }
        let typed = (other[question.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return chosen + (typed.isEmpty ? [] : [typed])
    }

    private var primaryTitle: String {
        if index < questions.count - 1 { return "Next" }
        if delivery == .ended { return "Add to draft" }
        return delivery == nil ? "Submit" : "Send"
    }

    private func advance() {
        guard questions.indices.contains(index), !answer(for: questions[index]).isEmpty else { return }
        if index < questions.count - 1 {
            index += 1
        } else {
            let answers = Dictionary(uniqueKeysWithValues: questions.map { ($0.id, answer(for: $0)) })
            if delivery == .ended {
                let message = Companion.AsyncQuestionState.message(questions.map { ($0.id, $0.question) }, answers: answers)
                resolver?.copyToPrompt?(message)
            } else {
                submit(answers)
            }
        }
    }
}

/// Cards in the tray above the message box span its full width instead of their usual cap.
private struct CardFillsWidthKey: EnvironmentKey {
    static let defaultValue = false
}

/// Where the chat is, for its approval cards' header: "USA Archery › Deploy the site".
private struct ApprovalContextKey: EnvironmentKey {
    static let defaultValue: String? = nil
}

extension EnvironmentValues {
    var cardFillsWidth: Bool {
        get { self[CardFillsWidthKey.self] }
        set { self[CardFillsWidthKey.self] = newValue }
    }
    var approvalContext: String? {
        get { self[ApprovalContextKey.self] }
        set { self[ApprovalContextKey.self] = newValue }
    }
}

/// A "!" command you ran: the command, its output (the last lines, with the rest one click
/// away), and the exit code when it failed.
private struct ShellBlock: View {
    let item: DisplayItem
    @Environment(\.readerStyle) private var style
    @State private var expanded = false

    private var lines: [Substring] { (item.detail ?? "").split(separator: "\n", omittingEmptySubsequences: false) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("$ " + item.text).font(style.code.weight(.semibold)).textSelection(.enabled).lineLimit(2)
                Spacer(minLength: 8)
                switch item.toolState {
                case .running: ProgressView().controlSize(.small)
                case .done: Image(systemName: "checkmark").font(.caption).foregroundStyle(.secondary)
                case .failed: Text("failed").font(.caption.weight(.medium)).foregroundStyle(.orange)
                }
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(item.detail ?? "", forType: .string)
                } label: { Image(systemName: "doc.on.doc") }
                    .buttonStyle(.borderless)
                    .help("Copy output")
            }
            let output = (item.detail ?? "").trimmingCharacters(in: .newlines)
            if !output.isEmpty {
                let shown = expanded || lines.count <= 14 ? output : lines.suffix(14).joined(separator: "\n")
                ScrollView(.horizontal, showsIndicators: false) {
                    Text(shown).font(style.code).foregroundStyle(.secondary).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if lines.count > 14 {
                    Button(expanded ? "Show less" : "Show all \(lines.count) lines") { expanded.toggle() }
                        .buttonStyle(.link).font(.caption)
                }
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 8).fill(.quaternary.opacity(0.5)))
    }
}

/// A chat's transcript, for the action buttons in its replies (ReplyActions): whether a reply
/// is still the newest, and what was sent after it.
///
/// Reference type so `ChatView` passes one stable instance via `.environment(\.replyActionResolver, ...)`
/// across keystrokes and streaming tokens—only rows that actually contain an interactive block
/// call `context(for:)` and read the live items array.
final class ReplyActionResolver: Equatable {
    private let itemsProvider: () -> [DisplayItem]
    private let staticItems: [DisplayItem]?
    var send: (String) -> Void
    /// The thread's agent color, for the buttons.
    var tint: Color?
    /// Copies a button's prompt text into the main composer without sending.
    var copyToPrompt: ((String) -> Void)?

    init(items: [DisplayItem], send: @escaping (String) -> Void) {
        self.staticItems = items
        self.itemsProvider = { items }
        self.send = send
    }

    init(items: [DisplayItem], send: @escaping (String) -> Void, tint: Color? = nil, copyToPrompt: ((String) -> Void)? = nil) {
        self.staticItems = items
        self.itemsProvider = { items }
        self.send = send
        self.tint = tint
        self.copyToPrompt = copyToPrompt
    }

    init(itemsProvider: @escaping () -> [DisplayItem], send: @escaping (String) -> Void, tint: Color? = nil, copyToPrompt: ((String) -> Void)? = nil) {
        self.staticItems = nil
        self.itemsProvider = itemsProvider
        self.send = send
        self.tint = tint
        self.copyToPrompt = copyToPrompt
    }

    static func == (lhs: ReplyActionResolver, rhs: ReplyActionResolver) -> Bool {
        if lhs === rhs { return true }
        if let li = lhs.staticItems, let ri = rhs.staticItems {
            return li == ri && lhs.tint == rhs.tint
        }
        return false
    }

    func context(for id: UUID) -> ReplyActionContext? {
        let items = itemsProvider()
        guard let index = items.lastIndex(where: { $0.id == id }) else { return nil }
        let turns = items[(index + 1)...].lazy.map { item -> ReplyActions.Turn in
            switch item.kind {
            // Chatterbox's own messages (a sidequest's or work thread's result) and unsent queued
            // prompts aren't sent replies yet, so the latest reply's action buttons stay live.
            case .user: return (item.automatic == true || item.queued == true) ? .other : .user(item.text)
            case .assistant: return .reply
            default: return .other
            }
        }
        return ReplyActionContext(state: ReplyActions.state(following: turns), send: send, tint: tint, copyToPrompt: copyToPrompt)
    }
}

private struct ReplyActionResolverKey: EnvironmentKey { static let defaultValue: ReplyActionResolver? = nil }
extension EnvironmentValues {
    /// Set by a chat's transcript.
    var replyActionResolver: ReplyActionResolver? {
        get { self[ReplyActionResolverKey.self] }
        set { self[ReplyActionResolverKey.self] = newValue }
    }
}
