import ImageIO
import SwiftUI

/// Shared by the compact sidebar and full-window overview. Opening a card selects the
/// existing session; it never creates, copies or submits a conversation.
private struct ThreadCardScaleKey: EnvironmentKey { static let defaultValue: CGFloat = 1 }
private struct InStudioListKey: EnvironmentKey { static let defaultValue = false }
private struct ThreadCardFillsKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    /// In CardRows: a card fills its row's height, so the two side by side match.
    var threadCardFills: Bool {
        get { self[ThreadCardFillsKey.self] }
        set { self[ThreadCardFillsKey.self] = newValue }
    }
    /// Home's card size (its slider): every size in a thread's card or tile is multiplied by it.
    var threadCardScale: CGFloat {
        get { self[ThreadCardScaleKey.self] }
        set { self[ThreadCardScaleKey.self] = newValue }
    }
    /// True inside a Studio's session list or card grid so a linked project session marks itself as the Studio's project.
    var inStudioList: Bool {
        get { self[InStudioListKey.self] }
        set { self[InStudioListKey.self] = newValue }
    }
}

/// Marks a linked project session card/row shown inside its Studio.
struct StudioProjectBadge: View {
    var scale: CGFloat = 1
    var body: some View {
        Label("Studio Project", systemImage: "folder.fill")
            .font(.system(size: 9.5 * scale, weight: .semibold))
            .foregroundStyle(Color.accentColor)
            .padding(.horizontal, 6 * scale).padding(.vertical, 2 * scale)
            .background(Color.accentColor.opacity(0.16), in: Capsule())
            .lineLimit(1)
            .fixedSize()
    }
}

/// Selected and needs-you, kept apart on every session card and row (the sidebar, Home,
/// Studio lists): selected is a quiet accent tint, the same in light and dark; needs you is a
/// bar down a row's leading edge in the attention color, beside its own "Needs you" word or dot;
/// a card's border turns the attention color instead (Shelby, November 18). Never a full-card tint.
enum SessionMarks {
    static let selectedFill = Color.accentColor.opacity(0.2)
}

extension View {
    /// The needs-you bar, inside the leading edge.
    func needsYouBar(_ on: Bool) -> some View {
        overlay(alignment: .leading) {
            if on {
                Capsule().fill(Color.attention).frame(width: 4).padding(.vertical, 8).padding(.leading, 2)
                    .accessibilityHidden(true)
            }
        }
    }
}

private struct TitleRowBoundsKey: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? = nil
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = nextValue() ?? value
    }
}

struct ThreadCard: View {
    @Environment(\.inPinnedSection) private var inPinnedSection
    @Environment(\.inStudioList) private var inStudioList
    let session: ChatSession
    private var activeSubagents: [BackgroundTask] { session.backgroundTasks.filter { $0.kind == .agent } }
    private var effectiveChildren: [ChatSession] { model.childChats(of: session) }
    private var childWaiting: Bool { effectiveChildren.contains(where: \.isWaitingOnYou) }
    private var childRunning: Bool { effectiveChildren.contains { $0.isRunning || $0.hasBackgroundWork } }
    private var childUnread: Bool { effectiveChildren.contains { Attention.shared.unread.contains($0.id) } }
    private var needsYou: Bool { !iconOnly && (session.isWaitingOnYou || childWaiting) }
    private var isStudioProject: Bool { inStudioList && session.record.projectFolder != nil }
    private var compactStudioCard: Bool { inStudioList && !expanded }
    private var compactPinnedCard: Bool { inPinnedSection && !expanded }
    private var showsStudioStage: Bool { compactStudioCard && showsThumbnail }
    private var hasLinkedStudioShortcut: Bool { !iconOnly && !isStudioProject && model.linkedStudio(for: session.record.projectFolder) != nil }
    private var hasBrowserTabsShortcut: Bool { !iconOnly && AgentBrowserClient.shared.tabCount(forSession: session.id) > 0 }
    private var trailingShortcutWidth: CGFloat {
        let count = (hasLinkedStudioShortcut ? 1 : 0) + (hasBrowserTabsShortcut ? 1 : 0)
        if count == 2 { return 40 * scale }
        if count == 1 { return 22 * scale }
        return 0
    }
    @State private var loadedProjectIcon: NSImage?
    @State private var loadedThumbnail: NSImage?

    private var projectIcon: NSImage? {
        guard let folder = session.record.projectFolder else { return nil }
        return ProjectIcons.shared.icons[folder] ?? loadedProjectIcon
    }
    private var deskAgent: Companion.DeskAgent? {
        DeskModel.shared.agent(for: session)
    }
    private var gitDrift: (text: String, behind: Int)? {
        guard let status = GitStatusStore.shared.status(for: session.record.projectFolder),
              let drift = status.mainDriftText else { return nil }
        return (drift, status.behindMain ?? 0)
    }
    private var showsTodayTurns: Bool { projectSort == ProjectSort.active.rawValue && session.record.projectFolder != nil }
    private var showsOrigin: Bool { showOrigin || (model.isPinnedThread(session) && inPinnedSection) }
    private var showsInlineStudioProjectBadge: Bool { isStudioProject && !showsStudioStage }
    var expanded = false
    var iconOnly = false
    var selected = false
    var showsThumbnail = false
    var showOrigin = false
    var showHubOriginBelowTitle = false
    var deskStatus: Companion.DeskCardStatus? = nil
    var onOpenContext: (() -> Void)? = nil
    let open: () -> Void
    @State private var hovered = false
    @Environment(\.threadCardScale) private var scale
    @Environment(\.threadCardFills) private var fills
    @AppStorage(ProjectSort.key) private var projectSort = ProjectSort.recent.rawValue
    @AppStorage("sidebarTagPills") private var showsTagPills = true
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.readerStyle) private var readerStyle
    @Environment(AppModel.self) private var model
    private var hubOriginText: String? {
        guard showHubOriginBelowTitle else { return nil }
        return SessionOriginLabel.hubOnlyText(for: session, in: model)
    }
    private var hasCompactFooter: Bool {
        showsOrigin || gitDrift != nil || showsTodayTurns || relation != nil
    }
    private var compactCardHeight: CGFloat {
        if showsTagPills && !model.allTags.isEmpty {
            return (hasCompactFooter ? 104 : 98) * scale
        }
        if inPinnedSection || hasCompactFooter || showsInlineStudioProjectBadge || hubOriginText != nil || deskStatus != nil {
            return 82 * scale
        }
        return 68 * scale
    }
    private var hasActiveStatus: Bool {
        session.isWaitingOnYou || session.isRunning || session.hasBackgroundWork || Attention.shared.unread.contains(session.id)
            || childWaiting || childRunning || childUnread
    }

    private var localComputerIcon: some View {
        ComputerIcon(Flavor.localComputer)
    }
    private var title: String { session.record.projectFolder != nil ? session.projectName : session.title }
    private var status: String {
        if session.record.archivedAt != nil { return "Archived" }
        if session.isWaitingOnYou || childWaiting { return "Needs you" }
        if session.isRunning || childRunning { return "Working" }
        if session.hasBackgroundWork { return "Background work" }
        if Attention.shared.unread.contains(session.id) || childUnread { return "New reply" }
        return "Ready"
    }
    private var messageCount: Int { session.listSummary?.messageCount ?? session.items.filter { $0.kind == .user || $0.kind == .assistant }.count }
    private var tint: Color { readerStyle.color(for: session) }
    private var activityIndicator: some View {
        SessionActivityIndicator(session: session, hideIdle: !expanded && !iconOnly,
                                 childActive: childRunning, childWaiting: childWaiting, childUnread: childUnread)
    }
    // Cards are also used outside List, where listRowBackground cannot highlight them.
    // Selection is a quiet accent tint; needs you is the leading bar (needsYouBar), never a fill.
    private var cardBackground: Color {
        if selected { return SessionMarks.selectedFill }
        return Color.primary.opacity(hovered ? 0.10 : 0.055)
    }
    private var relation: String? {
        if session.record.automationID != nil { return "Automation" }
        if session.record.workOf != nil && !model.isAgentWork(session) { return "Work" }
        if let branch = session.record.worktreeBranch { return branch }
        return nil
    }

    /// Hero logo header for compact cards without a thumbnail: 22pt project logo with the model icon
    /// to its right (or 20pt model icon matching its height), and one status/time slot on the right.
    private var heroHeader: some View {
        let iconSide: CGFloat = (expanded ? 32 : 22) * scale
        let radius: CGFloat = (expanded ? 8 : 5.5) * scale
        return HStack(alignment: .center, spacing: 6) {
            if let agent = deskAgent {
                HStack(spacing: 6 * scale) {
                    DeskAgentAvatar(agent: agent, size: iconSide)
                    SessionProviderIcon(session: session, size: (expanded ? 16 : 14) * scale)
                }
            } else if let icon = projectIcon {
                HStack(spacing: 6 * scale) {
                    Image(nsImage: icon).resizable().scaledToFit()
                        .frame(width: iconSide, height: iconSide)
                        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))
                    SessionProviderIcon(session: session, size: (expanded ? 16 : 14) * scale)
                }
            } else {
                SessionProviderIcon(session: session, size: (expanded ? 24 : 20) * scale)
                    .frame(height: iconSide, alignment: .center)
            }
            Spacer(minLength: 0)
            HStack(spacing: 5) {
                if let onOpenContext {
                    Button(action: onOpenContext) {
                        Image(systemName: "doc.text")
                            .font(.system(size: 11 * scale))
                            .foregroundStyle(hovered ? .primary : .secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Edit CONTEXT.md")
                }
                if !session.queuedItems.isEmpty {
                    QueuedCountBadge(count: session.queuedItems.count, isRunning: session.isRunning, accent: readerStyle.queuedColor, scale: scale)
                }
                if expanded {
                    Text(status).font(.system(size: 10.5 * scale, weight: .medium)).lineLimit(1)
                    activityIndicator
                } else if hasActiveStatus {
                    activityIndicator
                } else {
                    ageText
                }
            }
        }
        .task(id: session.record.projectFolder) { ProjectIcons.shared.load(session.record.projectFolder) }
    }

    private var ageText: some View {
        Text(ShortAge.string(since: session.lastActivity))
            .font(.caption2.monospacedDigit())
            .foregroundStyle(Color.metadata)
            .fixedSize()
    }

    /// Active subagents running inside this session, always shown while running.
    @ViewBuilder
    private func subagentsSection(_ tasks: [BackgroundTask]) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(tasks) { task in
                ActiveSubagentCardRow(task: task, session: session, scale: scale)
            }
        }
    }

    /// Child threads (worktrees, work threads, sidequests, sidechats) rendered inside every card,
    /// capped at three until Show more (active/waiting children always show first).
    @ViewBuilder
    private func childrenSection(_ children: [ChatSession]) -> some View {
        let expansion = FamilyExpansion.shared
        let visible = expansion.visible(children, of: session.id)
        if expansion.collapsed.contains(session.id) {
            FamilyCollapsedLine(parent: session.id, children: children, scale: scale, leading: 2)
        } else {
            VStack(alignment: .leading, spacing: 3) {
                ForEach(visible.shown) { child in
                    ChildChatCardRow(chat: child, scale: scale)
                        #if DEBUG
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { MacHomeDebug.childRows[child.id] = $0 }
                        #endif
                }
                HStack(spacing: 8 * scale) {
                    if visible.hidden > 0 || expansion.ids.contains(session.id) {
                        Button { withAnimation(.smooth(duration: 0.2)) { expansion.toggle(session.id) } } label: {
                            Text(expansion.ids.contains(session.id) ? "Show less" : "Show \(visible.hidden) more")
                                .font(.system(size: 10 * scale, weight: .medium)).foregroundStyle(Color.accentColor)
                                .padding(.horizontal, 6 * scale).padding(.vertical, 2 * scale).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        #if DEBUG
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { MacHomeDebug.familyToggles[session.id] = $0 }
                        #endif
                    }
                    Button { withAnimation(.smooth(duration: 0.2)) { expansion.toggleCollapsed(session.id) } } label: {
                        Text("Hide").font(.system(size: 10 * scale, weight: .medium)).foregroundStyle(.secondary)
                            .padding(.horizontal, 6 * scale).padding(.vertical, 2 * scale).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Collapse this session's child threads")
                }
            }
        }
    }

    /// Compact rounded tinted pill showing an open linked Desk card's status.
    private func deskStatusRow(_ status: Companion.DeskCardStatus) -> some View {
        let shape = RoundedRectangle(cornerRadius: 7 * scale, style: .continuous)
        return HStack(spacing: 5 * scale) {
            Image(systemName: MacViewIcons.shared.icon(for: .desk))
                .font(.system(size: 10 * scale, weight: .semibold))
            Text(status.shortLabel)
                .font(.system(size: 10.5 * scale, weight: .semibold))
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .foregroundStyle(status.color)
        .padding(.horizontal, 7 * scale)
        .padding(.vertical, 3.5 * scale)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(shape.fill(status.color.opacity(0.14)))
        .overlay(shape.strokeBorder(status.color.opacity(0.28), lineWidth: 0.75))
        .help("Desk: \(status.accessibilityLabel)")
        .accessibilityLabel("Desk: \(status.accessibilityLabel)")
    }

    private var ageLabel: some View {
        ageText
    }

    private var backendIcon: some View {
        HStack(spacing: 5) {
            if let agent = deskAgent {
                DeskAgentAvatar(agent: agent, size: (expanded ? 24 : 16) * scale)
            } else if let icon = projectIcon {
                Image(nsImage: icon).resizable().scaledToFit()
                    .frame(width: (expanded ? 24 : 16) * scale, height: (expanded ? 24 : 16) * scale)
                    .clipShape(RoundedRectangle(cornerRadius: expanded ? 5 : 3.5, style: .continuous))
            }
            SessionProviderIcon(session: session, size: (expanded ? 19 : 13) * scale)
        }
        .task(id: "\(session.record.projectFolder ?? "")|\(ProjectIcons.shared.editRevision)") {
            loadedProjectIcon = await ProjectIcons.shared.loadIcon(session.record.projectFolder)
        }
    }

    private var agentBadge: some View {
        Image(session.record.provider.iconName).resizable().scaledToFit()
            .foregroundStyle(tint).frame(width: 11 * scale, height: 11 * scale)
            .padding(4)
            .background(Circle().fill(Color.black.opacity(0.72)))
            .overlay(Circle().strokeBorder(Color.white.opacity(0.18)))
            .padding(4)
    }

    /// The project's logo, else the thread's newest image, with its agent in the corner; else the agent.
    @ViewBuilder private var tileFace: some View {
        if let icon = projectIcon {
            // A project's logo comes first: it says which project at a glance.
            Image(nsImage: icon).resizable().scaledToFit()
                .frame(width: 44 * scale, height: 44 * scale)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .frame(width: 64 * scale, height: 64 * scale)
                .overlay(alignment: .bottomTrailing) { agentBadge }
        } else if let thumbnail = ThreadThumbnails.shared.images[session.id] ?? loadedThumbnail {
            Image(nsImage: thumbnail).resizable().scaledToFill()
                .frame(width: 64 * scale, height: 64 * scale)
                .overlay(alignment: .bottomTrailing) { agentBadge }
        } else {
            Image(session.record.provider.iconName).resizable().scaledToFit()
                .foregroundStyle(tint).frame(width: 28 * scale, height: 28 * scale)
        }
    }

    var body: some View {
        Button(action: open) {
            if iconOnly {
                VStack(spacing: 6) {
                    ZStack(alignment: .topTrailing) {
                        tileFace
                            .frame(width: 64 * scale, height: 64 * scale)
                            .background(cardBackground, in: RoundedRectangle(cornerRadius: 14))
                            .clipShape(RoundedRectangle(cornerRadius: 14))
                            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Color.primary.opacity(0.16)))
                            .needsYouBar(session.isWaitingOnYou)
                        activityIndicator.padding(8)
                    }
                    Text(title).font(.system(size: 8.5 * scale, weight: .medium)).lineLimit(2)
                        .multilineTextAlignment(.center).frame(height: 24 * scale, alignment: .top)
                    if showsOrigin { SessionOriginLabel(session: session) }
                }.frame(width: 80 * scale, height: 94 * scale)
                    .task(id: session.record.projectFolder) { ProjectIcons.shared.load(session.record.projectFolder) }
                    .background(selected ? SessionMarks.selectedFill : Color.clear, in: RoundedRectangle(cornerRadius: 14))
                    .contentShape(Rectangle())
            } else {
            let thumbnailImage = (showsThumbnail && !compactPinnedCard) ? (ThreadThumbnails.shared.images[session.id] ?? loadedThumbnail) : nil
            let subagents = activeSubagents
            let children = effectiveChildren
            VStack(alignment: .leading, spacing: expanded ? 10 : showsStudioStage ? 5 : 6) {
                // In Studios, every card keeps a uniform 16:9 stage (thumbnail or subtle icon placeholder)
                // so cards with and without images stay aligned across the grid.
                if showsStudioStage || thumbnailImage != nil {
                    VStack(alignment: .leading, spacing: 5) {
                        Color.primary.opacity(thumbnailImage == nil ? 0.05 : 0)
                            .aspectRatio(compactStudioCard ? 16 / 9 : 16 / 10, contentMode: .fit)
                            .frame(maxWidth: .infinity)
                            .overlay {
                                if let thumbnail = thumbnailImage {
                                    Image(nsImage: thumbnail).resizable().scaledToFill()
                                } else if let agent = deskAgent {
                                    DeskAgentAvatar(agent: agent, size: 32 * scale)
                                } else if let icon = projectIcon {
                                    Image(nsImage: icon).resizable().scaledToFit()
                                        .frame(width: 30 * scale, height: 30 * scale)
                                        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                                        .opacity(0.85)
                                } else {
                                    SessionProviderIcon(session: session, size: 22 * scale)
                                        .opacity(0.28)
                                }
                            }
                            .overlay(alignment: .topLeading) {
                                if showsStudioStage && isStudioProject {
                                    Label("Studio Project", systemImage: "folder.fill")
                                        .font(.system(size: 9 * scale, weight: .semibold))
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 6 * scale).padding(.vertical, 2.5 * scale)
                                        .background(Color.black.opacity(0.68), in: Capsule())
                                        .overlay(Capsule().strokeBorder(Color.accentColor.opacity(0.65), lineWidth: 0.75))
                                        .padding(6 * scale)
                                }
                            }
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                            .accessibilityLabel(thumbnailImage != nil ? "Latest image in " + title : title)
                        HStack(spacing: 5) {
                            HStack(spacing: 5 * scale) {
                                if let agent = deskAgent {
                                    DeskAgentAvatar(agent: agent, size: (expanded ? 24 : 16) * scale)
                                    SessionProviderIcon(session: session, size: (expanded ? 16 : 12) * scale)
                                } else if let icon = projectIcon {
                                    Image(nsImage: icon).resizable().scaledToFit()
                                        .frame(width: (expanded ? 24 : 16) * scale, height: (expanded ? 24 : 16) * scale)
                                        .clipShape(RoundedRectangle(cornerRadius: expanded ? 5 : 4, style: .continuous))
                                        .overlay(RoundedRectangle(cornerRadius: expanded ? 5 : 4, style: .continuous).strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))
                                    SessionProviderIcon(session: session, size: (expanded ? 16 : 12) * scale)
                                } else {
                                    SessionProviderIcon(session: session, size: (expanded ? 19 : 14) * scale)
                                }
                            }
                            Spacer(minLength: 0)
                            if !session.queuedItems.isEmpty {
                                QueuedCountBadge(count: session.queuedItems.count, isRunning: session.isRunning, accent: readerStyle.queuedColor, scale: scale)
                            }
                            if expanded {
                                Text(status).font(.system(size: 10.5 * scale, weight: .medium)).lineLimit(1)
                                activityIndicator
                            } else if hasActiveStatus {
                                activityIndicator
                            } else {
                                ageText
                            }
                        }
                        .frame(height: (expanded ? 24 : 16) * scale)
                        .task(id: session.record.projectFolder) { ProjectIcons.shared.load(session.record.projectFolder) }
                    }
                } else {
                    heroHeader
                }
                if showsStudioStage {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(alignment: .firstTextBaseline, spacing: 4) {
                            if model.isPinnedThread(session), !inPinnedSection { PinnedMark() }
                            // Up to two lines (Shelby, 2026-12-08).
                            if Flavor.studioConfigured { localComputerIcon }
                            Text(title).font(.system(size: 12 * scale, weight: .semibold))
                                .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(.trailing, hasBrowserTabsShortcut ? 22 * scale : 0)
                        .frame(minHeight: 16 * scale)
                        .anchorPreference(key: TitleRowBoundsKey.self, value: .bounds) { $0 }
                        if !subagents.isEmpty {
                            subagentsSection(subagents)
                        }
                        if !children.isEmpty {
                            childrenSection(children)
                        }
                    }
                } else {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(alignment: .firstTextBaseline, spacing: 4) {
                            if model.isPinnedThread(session), !inPinnedSection { PinnedMark() }
                            // Up to two lines in every size (Shelby, 2026-12-08).
                            if Flavor.studioConfigured { localComputerIcon }
                            Text(title).font(.system(size: (expanded ? 15 : 12) * scale, weight: .semibold))
                                .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(.trailing, trailingShortcutWidth)
                        .anchorPreference(key: TitleRowBoundsKey.self, value: .bounds) { $0 }
                        if let origin = hubOriginText {
                            Text(origin)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .help(origin)
                        }
                        if showsInlineStudioProjectBadge { StudioProjectBadge(scale: scale) }
                        if expanded, let parentID = session.record.sidechatOf {
                            ParentThreadLabel(parentID: parentID)
                        }
                        if !session.tags.isEmpty {
                            if expanded {
                                TagPills(tags: session.tags)
                            } else if showsTagPills {
                                TagPills(tags: session.tags)
                                    .frame(height: 17 * scale, alignment: .topLeading)
                                    .clipped()
                            }
                        }
                        if !subagents.isEmpty {
                            subagentsSection(subagents)
                        }
                        if let deskStatus {
                            if !expanded && children.isEmpty && !hasCompactFooter {
                                Spacer(minLength: 0)
                            }
                            deskStatusRow(deskStatus)
                        }
                        if !children.isEmpty {
                            childrenSection(children)
                        }
                        if expanded || hasCompactFooter {
                            if expanded { Spacer(minLength: 0) }
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                if expanded {
                                    Text("\(session.record.backend.label) · \(messageCount) \(messageCount == 1 ? "message" : "messages")")
                                        .font(.caption).foregroundStyle(Color.metadata).lineLimit(1)
                                } else if showsOrigin {
                                    SessionOriginLabel(session: session)
                                } else if let drift = gitDrift {
                                    Label(drift.text, systemImage: "arrow.triangle.branch").font(.caption2).lineLimit(1)
                                        .foregroundStyle(drift.behind > 20 ? Color.orange : Color.secondary)
                                } else if showsTodayTurns {
                                    let today = session.activityRank.day
                                    let todayLabel = today == 0 ? "None today" : "\(today) today"
                                    let todayHelp = today == 1 ? "1 turn started in the last 24 hours" : "\(today) turns started in the last 24 hours"
                                    Label(todayLabel, systemImage: "flame")
                                        .font(.caption2).lineLimit(1)
                                        .help(todayHelp)
                                        .foregroundStyle(today == 0 ? Color.secondary : Color.orange)
                                } else if let relation {
                                    Label(relation, systemImage: relation == "Work" ? "arrow.turn.down.right" : session.record.sidechatOf != nil && !model.isAgentWork(session) ? "bubble.left.and.bubble.right" : "arrow.triangle.branch")
                                        .font(.caption2).foregroundStyle(Color.metadata).lineLimit(1)
                                }
                                Spacer(minLength: 0)
                                if expanded { ageLabel }
                            }
                            .frame(height: (expanded ? 18 : 14) * scale)
                        }
                    }
                }
            }
            .padding(.horizontal, (expanded ? 16 : showsStudioStage ? 8 : 10) * scale)
            .padding(.top, (expanded ? 16 : showsStudioStage ? 8 : 9) * scale)
            .padding(.bottom, (expanded ? 16 : showsStudioStage ? 8 : 11) * scale)
            .frame(
                maxWidth: .infinity,
                minHeight: expanded ? 140 * scale : showsStudioStage ? nil : compactCardHeight,
                maxHeight: fills ? .infinity : nil,
                alignment: .topLeading
            )
            .background(cardBackground, in: RoundedRectangle(cornerRadius: 12))
            .overlay {
                // Studio's linked project: subtle accent border; waiting-on-you uses the status corner's yellow (!) icon.
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(
                        isStudioProject ? Color.accentColor.opacity(hovered || selected ? 0.65 : 0.38)
                            : Color.primary.opacity(hovered ? 0.28 : 0.12),
                        lineWidth: 1
                    )
            }
            .contentShape(RoundedRectangle(cornerRadius: 12))
            }
        }
        .buttonStyle(.plain)
        .task(id: (iconOnly || showsThumbnail) ? ThreadThumbnails.key(session) : "") {
            if iconOnly || showsThumbnail { loadedThumbnail = await ThreadThumbnails.shared.load(session) }
        }
        .task(id: "\(session.record.projectFolder ?? "")|\(ProjectIcons.shared.editRevision)") {
            loadedProjectIcon = await ProjectIcons.shared.loadIcon(session.record.projectFolder)
        }
        .overlayPreferenceValue(TitleRowBoundsKey.self) { anchor in
            GeometryReader { proxy in
                let showStudio = !showsStudioStage && hasLinkedStudioShortcut
                let showBrowser = hasBrowserTabsShortcut
                if (showStudio || showBrowser), let anchor {
                    let rect = proxy[anchor]
                    let totalWidth: CGFloat = (showStudio && showBrowser) ? 38 : 18
                    HStack(spacing: 2) {
                        if showBrowser {
                            SessionBrowserShortcut(session: session, compact: true)
                                .fixedSize()
                                .frame(width: 18, height: 18, alignment: .center)
                        }
                        if showStudio {
                            LinkedStudioShortcut(folder: session.record.projectFolder, compact: true)
                                .fixedSize()
                                .frame(width: 18, height: 18, alignment: .center)
                        }
                    }
                    .frame(width: totalWidth, height: 18, alignment: .trailing)
                    .offset(x: rect.maxX - totalWidth, y: rect.midY - 9)
                }
            }
        }
        #if DEBUG
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { MacHomeDebug.cards[session.id] = $0 }
        #endif
        .onHover { hovered = $0 }
        .help("\(title) — \(status)\(relation.map { " · " + $0 } ?? "")")
        .accessibilityLabel("Open \(title)")
        .accessibilityValue("\(status)\(relation.map { ", " + $0 } ?? "")")
    }
}

private struct ParentThreadLabel: View {
    @Environment(AppModel.self) private var model
    let parentID: UUID
    var body: some View {
        if let parent = model.session(id: parentID) {
            Text("In \(parent.record.projectFolder != nil ? parent.projectName : parent.title)")
                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
    }
}

struct HomeThreadGroup: Identifiable {
    let id: String
    let title: String
    let threads: [ChatSession]
}

enum HomeThreadFilter: String, CaseIterable, Identifiable {
    case all = "All", needsYou = "Needs you", working = "Working"
    var id: Self { self }
}

enum HomeThreadPage: String, CaseIterable, Identifiable {
    case projects = "Projects", studios = "Studios", chats = "Chats", archive = "Archive"
    var id: Self { self }
    var icon: String {
        switch self {
        case .projects: "folder"
        case .studios: "square.stack.3d.up"
        case .chats: "bubble.left.and.bubble.right"
        case .archive: "archivebox"
        }
    }
}

/// Home deliberately ignores collapsed sidebar groups: an overview must not hide
/// a Studio's threads just because its navigation heading is folded.
@MainActor
enum HomeThreads {
    /// Whether a thread passes Home's search and All / Needs you / Working filter.
    static func matches(_ session: ChatSession, _ model: AppModel, search: String, filter: HomeThreadFilter) -> Bool {
        let needle = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let attention = session.isWaitingOnYou || Attention.shared.unread.contains(session.id)
        guard filter != .needsYou || attention, filter != .working || session.isRunning || session.hasBackgroundWork else { return false }
        return needle.isEmpty || [session.title, session.projectName, model.studio(for: session)?.name ?? "", session.record.worktreeBranch ?? ""]
            .contains { $0.localizedCaseInsensitiveContains(needle) }
    }

    static func groups(_ model: AppModel, search: String = "", filter: HomeThreadFilter = .all) -> [HomeThreadGroup] {
        var seen = Set<UUID>()
        func matching(_ session: ChatSession) -> Bool { matches(session, model, search: search, filter: filter) }
        func group(_ id: String, _ title: String, _ candidates: [ChatSession]) -> HomeThreadGroup {
            let threads = candidates.filter { seen.insert($0.id).inserted }.filter(matching)
            return HomeThreadGroup(id: id, title: title, threads: threads)
        }
        func family(_ root: ChatSession) -> [ChatSession] {
            var threads = [root] + model.sidechats(of: root)
            if root.record.projectFolder != nil || root.record.convertedProjectFolder != nil {
                for branch in model.worktrees(of: root) { threads += [branch] + model.sidechats(of: branch) }
            }
            // Sidequests show inside their chat's card.
            return threads.filter { !model.showsInsideParentCard($0) }
        }
        var result = [group("projects", "Projects", model.sidebarProjects.flatMap(family))]
        for studio in model.activeStudios {
            result.append(group(studio.id.uuidString, studio.name, model.chats(in: studio).flatMap(family)))
        }
        result.append(group("chats", "Chats", model.sidebarChats.flatMap(family)))
        result.append(group("agents", "Agents", model.sidebarAgents.flatMap(family)))
        // Include orphaned worktrees or other active records without duplicating families.
        result.append(group("other", "Other threads", model.activeSessions.filter { $0.record.agentID == nil }.sorted { $0.lastActivity > $1.lastActivity }))
        return result.filter { !$0.threads.isEmpty }
    }
    /// Partition the overview without changing the combined chooser used by Command Center.
    static func groups(_ model: AppModel, page: HomeThreadPage, search: String = "", filter: HomeThreadFilter = .all) -> [HomeThreadGroup] {
        if page == .archive {
            let archived = model.archivedSessions.filter { matches($0, model, search: search, filter: filter) }
            return archived.isEmpty ? [] : [HomeThreadGroup(id: "archive", title: "Archived threads", threads: archived)]
        }
        let studioIDs = Set(model.activeStudios.map { $0.id.uuidString })
        return groups(model, search: search, filter: filter).compactMap { group in
            guard group.id != "agents" else { return nil }
            let threads = group.threads.filter { session in
                guard session.record.agentID == nil else { return false }
                let destination: HomeThreadPage
                if group.id == "projects" { destination = .projects }
                else if studioIDs.contains(group.id) { destination = .studios }
                else if group.id == "other", session.record.studioID.map({ studioIDs.contains($0.uuidString) }) == true { destination = .studios }
                else if group.id == "other", session.record.projectFolder != nil || session.record.worktreeOf != nil || session.record.convertedProjectFolder != nil { destination = .projects }
                else { destination = .chats }
                return destination == page
            }
            return threads.isEmpty ? nil : HomeThreadGroup(id: group.id, title: group.title, threads: threads)
        }
    }

}

/// Clean monochrome icon toggle (white/primary active pill with opposite icon color; no blue accent).
struct MonochromeIconToggle<Value: Hashable>: View {
    struct Option: Identifiable {
        let value: Value
        let icon: String
        let label: String
        var help: String? = nil
        var id: Value { value }
    }

    @Binding var selection: Value
    let options: [Option]
    var compact: Bool = true
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let activeBackground = colorScheme == .dark ? Color.white : Color.black
        let activeForeground = colorScheme == .dark ? Color.black : Color.white
        let itemWidth: CGFloat = compact ? 23 : 28
        let itemHeight: CGFloat = compact ? 18 : 22

        HStack(spacing: 2) {
            ForEach(options) { option in
                let isSelected = selection == option.value
                Button {
                    withAnimation(.easeInOut(duration: 0.14)) {
                        selection = option.value
                    }
                } label: {
                    Image(systemName: option.icon)
                        .font(.system(size: compact ? 10.5 : 12, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(isSelected ? activeForeground : Color.secondary)
                        .frame(width: itemWidth, height: itemHeight)
                        .background(
                            RoundedRectangle(cornerRadius: compact ? 4.5 : 5.5, style: .continuous)
                                .fill(isSelected ? activeBackground : Color.clear)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(option.help ?? option.label)
                .accessibilityLabel(option.label)
                .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
            }
        }
        .padding(2)
        .background(
            RoundedRectangle(cornerRadius: compact ? 6.5 : 7.5, style: .continuous)
                .fill(Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.08))
        )
    }
}

/// Standard monochrome List / Cards toggle used across sidebar and overview headers.
struct ListCardsToggle: View {
    @Binding var cards: Bool
    var compact: Bool = true
    var listIcon: String = "list.bullet"
    var listLabel: String = "List"
    var cardsIcon: String = "square.grid.2x2"
    var cardsLabel: String = "Cards"

    var body: some View {
        MonochromeIconToggle(
            selection: $cards,
            options: [
                .init(value: false, icon: listIcon, label: listLabel),
                .init(value: true, icon: cardsIcon, label: cardsLabel),
            ],
            compact: compact
        )
    }
}

struct DesktopOverviewControls: View {
    var compact = false
    @Environment(AppModel.self) private var model
    @AppStorage("macActivitySidebarCards") private var activityCards = true
    @AppStorage("macProjectsSidebarCards") private var projectsCards = true
    @AppStorage("macChatsSidebarCards") private var chatsCards = false
    @AppStorage("macStudioSidebarCards") private var studioCards = false
    private var cards: Binding<Bool> {
        Binding(get: { model.showingActivity ? activityCards : model.studioSidebarID != nil ? studioCards : model.showingChatsSidebar ? chatsCards : projectsCards },
                set: { if model.showingActivity { activityCards = $0 } else if model.studioSidebarID != nil { studioCards = $0 } else if model.showingChatsSidebar { chatsCards = $0 } else { projectsCards = $0 } })
    }
    var body: some View {
        ListCardsToggle(cards: cards, compact: compact)
            .help("List or cards")
    }
}

#if DEBUG
@MainActor enum MacHomeDebug {
    /// Pinned cards and inspector rows, by thread.
    static var cards: [UUID: CGRect] = [:]
    /// Child rows inside cards, and the cards' Show more / Show less buttons.
    static var childRows: [UUID: CGRect] = [:]
    static var familyToggles: [UUID: CGRect] = [:]
    /// Left-column entries: "pinned" or a Studio's id.
    static var entries: [String: CGRect] = [:]
    static var pinnedGroups: [String: CGRect] = [:]
    static var column: CGRect = .zero
    static var activity: CGRect = .zero
    static var preview: CGRect = .zero
    static var openChat: CGRect = .zero
    static var filter: CGRect = .zero
    /// The thread the inspector shows, and the pixel size of its preview image.
    static var inspected: UUID?
    static var listed: [UUID] = []
    static var previewPixels: CGSize = .zero
}
#endif


/// Each thread's newest image, as a small thumbnail for its Home tile: one it generated, one a
/// reply pointed to, or one you attached. Backed by cost-bounded NSCaches so memory stays
/// capped and loading one thumbnail never invalidates unrelated cards.
@MainActor
final class ThreadThumbnails {
    static let shared = ThreadThumbnails()

    struct CacheView {
        fileprivate let cache: NSCache<NSUUID, NSImage>
        subscript(_ id: UUID) -> NSImage? {
            cache.object(forKey: id as NSUUID)
        }
    }

    private let smallCache: NSCache<NSUUID, NSImage> = {
        let c = NSCache<NSUUID, NSImage>()
        c.countLimit = 80
        c.totalCostLimit = 32 * 1024 * 1024
        return c
    }()
    private let largeCache: NSCache<NSUUID, NSImage> = {
        let c = NSCache<NSUUID, NSImage>()
        c.countLimit = 12
        c.totalCostLimit = 64 * 1024 * 1024
        return c
    }()

    var images: CacheView { CacheView(cache: smallCache) }
    /// The same newest image decoded large, for Studios' preview cards and inspector.
    var largeImages: CacheView { CacheView(cache: largeCache) }

    private var keys: [UUID: String] = [:]
    private var sources: [UUID: URL] = [:]
    private var largeSources: [UUID: URL] = [:]
    private var smallInFlight: [UUID: Task<NSImage?, Never>] = [:]
    private var largeInFlight: [UUID: Task<NSImage?, Never>] = [:]
    static let largeSide = 1600

    /// Changes when the chat gains a row, not while a reply streams into the last one.
    static func key(_ session: ChatSession) -> String {
        "\(session.id)|\(session.listSummary?.thumbnailPath ?? "")|\(session.items.count)|\(session.items.last?.id.uuidString ?? "")|\(session.items.last?.phase.rawValue ?? "")"
    }

    private func storeSmall(_ image: NSImage, for id: UUID) {
        let cost = max(1, Int(image.size.width * image.size.height * 4))
        smallCache.setObject(image, forKey: id as NSUUID, cost: cost)
    }

    private func storeLarge(_ image: NSImage, for id: UUID) {
        let cost = max(1, Int(image.size.width * image.size.height * 4))
        largeCache.setObject(image, forKey: id as NSUUID, cost: cost)
    }

    func refresh(_ session: ChatSession) {
        Task { _ = await load(session) }
    }

    /// Loads or returns the cached small thumbnail for `session`.
    func load(_ session: ChatSession) async -> NSImage? {
        let key = Self.key(session)
        let id = session.id
        if keys[id] == key {
            if let existing = smallCache.object(forKey: id as NSUUID) { return existing }
            if let task = smallInFlight[id] { return await task.value }
            if sources[id] == nil { return nil }
        }
        keys[id] = key
        guard let url = session.latestThumbnailURL() else {
            sources[id] = nil
            largeSources[id] = nil
            smallCache.removeObject(forKey: id as NSUUID)
            largeCache.removeObject(forKey: id as NSUUID)
            smallInFlight[id]?.cancel(); smallInFlight[id] = nil
            largeInFlight[id]?.cancel(); largeInFlight[id] = nil
            return nil
        }
        if sources[id] == url, let existing = smallCache.object(forKey: id as NSUUID) {
            return existing
        }
        if sources[id] == url, let task = smallInFlight[id] {
            return await task.value
        }
        sources[id] = url
        smallInFlight[id]?.cancel()
        let task = Task<NSImage?, Never> {
            // Wide enough for a card's full width on a Retina screen.
            let image = await Task.detached(priority: .utility) { Self.thumbnail(url, side: 480) }.value
            guard self.sources[id] == url else { return nil }
            if let image { self.storeSmall(image, for: id) }
            self.smallInFlight[id] = nil
            return image
        }
        smallInFlight[id] = task
        return await task.value
    }

    /// Decodes the newest image large, on demand: only cards and the inspector ask for it.
    func refreshLarge(_ session: ChatSession) {
        Task { _ = await loadLarge(session) }
    }

    func loadLarge(_ session: ChatSession) async -> NSImage? {
        _ = await load(session)
        let id = session.id
        guard let url = sources[id] else { return nil }
        if largeSources[id] == url, let existing = largeCache.object(forKey: id as NSUUID) {
            return existing
        }
        if largeSources[id] == url, let task = largeInFlight[id] {
            return await task.value
        }
        largeSources[id] = url
        largeInFlight[id]?.cancel()
        let task = Task<NSImage?, Never> {
            let image = await Task.detached(priority: .utility) { Self.thumbnail(url, side: Self.largeSide) }.value
            guard self.largeSources[id] == url else { return nil }
            if let image { self.storeLarge(image, for: id) }
            self.largeInFlight[id] = nil
            return image
        }
        largeInFlight[id] = task
        return await task.value
    }

    nonisolated static func thumbnail(_ url: URL, side: Int) -> NSImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: side,
              ] as CFDictionary) else { return nil }
        return NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
    }
}

/// The provider selected for the session, including Claude models routed through Codex.
struct SessionProviderIcon: View {
    let session: ChatSession
    var size: CGFloat = 13
    @Environment(\.readerStyle) private var readerStyle

    var body: some View {
        Image(session.record.provider.iconName).resizable().scaledToFit()
            .frame(width: size, height: size)
            .foregroundStyle(readerStyle.color(for: session))
            .accessibilityLabel(session.record.provider.label)
            .help(session.record.provider == session.record.backend ? session.record.provider.label : "Claude model via Codex")
    }
}

/// Shared by Project cards and Studio previews, rows and inspector headers.
struct SessionActivityIndicator: View {
    let session: ChatSession
    var hideIdle = false
    var childActive = false
    var childWaiting = false
    var childUnread = false
    @Environment(\.readerStyle) private var readerStyle

    private var isActive: Bool {
        session.isRunning || session.hasBackgroundWork || session.isWaitingOnYou || Attention.shared.unread.contains(session.id)
            || childActive || childWaiting || childUnread
    }

    var body: some View {
        if !hideIdle || isActive {
        Group {
            if session.isWaitingOnYou || childWaiting {
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color.attention)
            } else if session.isRunning || session.hasBackgroundWork || childActive {
                ActivitySpinner(color: (session.isRunning || childActive) ? readerStyle.color(for: session) : .secondary)
                    .frame(width: 10, height: 10)
            } else {
                Circle().fill((Attention.shared.unread.contains(session.id) || childUnread) ? .blue : .secondary.opacity(0.4))
                    .frame(width: 6, height: 6)
            }
        }
        .help(label)
        .accessibilityLabel(label)
        }
    }

    private var label: String {
        if session.isWaitingOnYou || childWaiting { return "Needs you" }
        if session.isRunning || childActive { return "\(session.record.provider.label) is working" }
        if session.hasBackgroundWork { return "Running in the background" }
        if Attention.shared.unread.contains(session.id) || childUnread { return "New reply" }
        return "Ready"
    }
}


/// Session cards a few to a row, each row as tall as its tallest card, the others stretched
/// to match (Shelby, 2026-12-08: "cards should be the same height, stretch if needed").
/// Lazy by row, as the grids it replaces were.
struct CardRows<Item: Identifiable, Card: View>: View {
    let items: [Item]
    var columns = 2
    var spacing: CGFloat = 8
    @ViewBuilder let card: (Item) -> Card

    var body: some View {
        let rows = stride(from: 0, to: items.count, by: max(1, columns)).map { Array(items[$0..<min($0 + max(1, columns), items.count)]) }
        LazyVStack(alignment: .leading, spacing: spacing) {
            ForEach(rows.indices, id: \.self) { index in
                let row = rows[index]
                HStack(alignment: .top, spacing: spacing) {
                    ForEach(row) { item in
                        card(item).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    }
                    // A short last row keeps its cards the width of the others.
                    ForEach(0..<(max(1, columns) - row.count), id: \.self) { _ in Color.clear.frame(maxWidth: .infinity, maxHeight: 0) }
                }
                .fixedSize(horizontal: false, vertical: true)
                .environment(\.threadCardFills, true)
            }
        }
    }
}
