import SwiftUI

struct ChatRow: View {
    @Environment(MobileStore.self) private var store
    @State private var projectIcon: UIImage?
    @State private var projectIconShown: String?
    let chat: Companion.ChatSummary
    var activity: String? = nil
    var status: String? = nil
    var isNew = false
    var open: () -> Void

    private var resolvedProjectIcon: UIImage? {
        if let projectIcon { return projectIcon }
        guard let rev = chat.projectIcon else { return nil }
        return store.imageCache.memoryImage(MobileStore.projectIconCacheKey(chat: chat.id, key: rev))
    }
    private var resolvedAgent: Companion.Agent? {
        guard chat.worktreeBranch == nil, let agents = store.latestAgents?.agents else { return nil }
        if let aid = chat.agentID, let match = agents.first(where: { $0.id == aid }) { return match }
        return agents.first(where: { $0.sessionID == chat.id })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Button(action: open) {
                HStack(alignment: .center, spacing: 10) {
                    if let agent = resolvedAgent {
                        HStack(spacing: 6) {
                            MobileAgentAvatar(agent: agent, size: 24)
                            Group {
                                if chat.bedrockModel != nil {
                                    Image(systemName: "cloud.fill")
                                        .resizable().scaledToFit().frame(width: 13, height: 13)
                                        .foregroundStyle(MobileConversationStyle.accent(for: "bedrock"))
                                } else {
                                    Image((Backend(rawValue: chat.backend) ?? .claude).iconName)
                                        .resizable().scaledToFit().frame(width: 13, height: 13)
                                        .foregroundStyle(MobileConversationStyle.accent(for: chat.backend))
                                }
                            }
                            .accessibilityLabel(chat.bedrockModel != nil ? "Bedrock" : Backend.label(chat.backend))
                        }
                    } else if let icon = resolvedProjectIcon, chat.worktreeBranch == nil {
                        HStack(spacing: 6) {
                            Image(uiImage: icon).resizable().scaledToFit()
                                .frame(width: 24, height: 24)
                                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))
                            Group {
                                if chat.bedrockModel != nil {
                                    Image(systemName: "cloud.fill")
                                        .resizable().scaledToFit().frame(width: 13, height: 13)
                                        .foregroundStyle(MobileConversationStyle.accent(for: "bedrock"))
                                } else {
                                    Image((Backend(rawValue: chat.backend) ?? .claude).iconName)
                                        .resizable().scaledToFit().frame(width: 13, height: 13)
                                        .foregroundStyle(MobileConversationStyle.accent(for: chat.backend))
                                }
                            }
                            .accessibilityLabel(chat.bedrockModel != nil ? "Bedrock" : Backend.label(chat.backend))
                        }
                    } else {
                        Group {
                            if chat.worktreeBranch != nil {
                                Image(systemName: "arrow.triangle.branch").frame(width: 16, height: 16)
                            } else if chat.bedrockModel != nil {
                                Image(systemName: "cloud.fill")
                                    .resizable().scaledToFit().frame(width: 16, height: 16)
                                    .foregroundStyle(MobileConversationStyle.accent(for: "bedrock"))
                            } else {
                                Image((Backend(rawValue: chat.backend) ?? .claude).iconName)
                                    .resizable().scaledToFit().frame(width: 16, height: 16)
                                    .foregroundStyle(MobileConversationStyle.accent(for: chat.backend))
                            }
                        }
                        .foregroundStyle(.secondary)
                        .accessibilityLabel(chat.bedrockModel != nil ? "Bedrock" : Backend.label(chat.backend))
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 5) {
                            if (store.hosts?.paired.count ?? 0) > 1 { ComputerIcon(store.defaultComputerLabel, displayName: store.computerLabel) }
                            Text(chat.worktreeBranch ?? chat.project ?? chat.title).lineLimit(1)
                        }
                        if let subtitle = chat.subtitle ?? (chat.project != nil ? chat.title : nil) {
                            Text(subtitle)
                                .font(.caption)
                                .foregroundStyle(chat.isWaitingOnYou ? Color.attention : Color.secondary)
                                .lineLimit(2)
                        }
                        if let status { Text(status).font(.caption).foregroundStyle(.secondary) }
                        if let activity { ActivityLine(text: activity) }
                    }
                    Spacer(minLength: 0)
                    if let queued = chat.queuedCount, queued > 0 {
                        MobileQueuedBadge(count: queued, isRunning: chat.isRunning)
                    }
                    if chat.isWaitingOnYou {
                        Image(systemName: "exclamationmark.circle.fill")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(Color.attention)
                    } else if chat.isRunning {
                        MobileWorkingMark()
                    } else if isNew {
                        Circle().fill(.blue).frame(width: 8, height: 8)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("chat-\(chat.id.uuidString)")
            .modifier(ComputerChatLabel(chat: chat))
            .accessibilityHint(chat.worktreeBranch != nil ? "Worktree of the project above" : "")
            // Pins keep their own actions instead of being nested inside the chat button.
            if let pins = chat.pins, !pins.isEmpty {
                MobilePinPills(pins: pins).padding(.leading, 24)
            }
        }
        .padding(.vertical, 2)
        // A worktree sits indented under its project.
        .padding(.leading, chat.worktreeBranch != nil ? 22 : 0)
        .opacity(store.isStale ? 0.3 : 1)
        .task(id: "\(chat.id.uuidString)|\(chat.projectIcon ?? "")|\(store.connection?.hosts.first ?? "")") {
            guard let rev = chat.projectIcon, chat.worktreeBranch == nil else { projectIcon = nil; projectIconShown = nil; return }
            if projectIcon != nil, projectIconShown == rev { return }
            if let loaded = try? await store.projectIcon(rev, in: chat.id) {
                projectIcon = loaded
                projectIconShown = rev
            }
        }
    }
}

/// Which families show all their children (ThreadFamilyLimit), for as long as the app runs.
@MainActor @Observable final class MobileFamilyExpansion {
    var ids: Set<UUID> = []
    func toggle(_ id: UUID) { if ids.contains(id) { ids.remove(id) } else { ids.insert(id) } }
    func visible(_ children: [Companion.ChatSummary], of parent: UUID) -> (shown: [Companion.ChatSummary], hidden: Int) {
        ThreadFamilyLimit.visible(children, expanded: ids.contains(parent), updatedAt: \.updatedAt) { $0.isWaitingOnYou || $0.isRunning }
    }
}

/// Persisted expanded/collapsed state for two-column collapsible nested chat cards across all
/// mobile card grids. Collapsed by default; keys include host identity so paired Macs never collide.
@MainActor @Observable final class MobileCardFamilyExpansion {
    static let shared = MobileCardFamilyExpansion()
    private static let defaultsKey = "mobileExpandedCardFamilies"
    private static let maxStoredKeys = 200

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var orderedKeys: [String]
    private(set) var expandedKeys: Set<String>

    init(defaults: UserDefaults = AppPreferences.defaults) {
        self.defaults = defaults
        let saved = defaults.stringArray(forKey: Self.defaultsKey) ?? []
        let trimmed = saved.count > Self.maxStoredKeys ? Array(saved.suffix(Self.maxStoredKeys)) : saved
        self.orderedKeys = trimmed
        self.expandedKeys = Set(trimmed)
    }

    private static func storageKey(_ parentID: UUID, host: String?) -> String {
        if let host, !host.isEmpty { return "\(host):\(parentID.uuidString)" }
        return parentID.uuidString
    }

    func isExpanded(_ parentID: UUID, host: String? = nil) -> Bool {
        expandedKeys.contains(Self.storageKey(parentID, host: host))
    }

    func toggle(_ parentID: UUID, host: String? = nil) {
        let key = Self.storageKey(parentID, host: host)
        if expandedKeys.contains(key) {
            expandedKeys.remove(key)
            orderedKeys.removeAll { $0 == key }
        } else {
            expandedKeys.insert(key)
            orderedKeys.removeAll { $0 == key }
            orderedKeys.append(key)
            if orderedKeys.count > Self.maxStoredKeys {
                let overflow = orderedKeys.count - Self.maxStoredKeys
                let evicted = orderedKeys.prefix(overflow)
                orderedKeys.removeFirst(overflow)
                for old in evicted { expandedKeys.remove(old) }
            }
        }
        defaults.set(orderedKeys, forKey: Self.defaultsKey)
    }
}

/// Two-column split layout for an expanded nested-chat card (`leading`, 1pt hairline `divider`,
/// `trailing`), automatically stacking vertically at accessibility text sizes or narrow widths.
struct SplitCardLayout: Layout {
    var leadingRatio: CGFloat = 0.44
    var minSplitWidth: CGFloat = 280
    var stackVertically: Bool = false

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard subviews.count == 3 else {
            let sizes = subviews.map { $0.sizeThatFits(proposal) }
            return CGSize(width: proposal.width ?? (sizes.map(\.width).max() ?? 0),
                          height: sizes.reduce(0) { $0 + $1.height })
        }
        let width = proposal.width ?? 340
        if stackVertically || width < minSplitWidth {
            let top = subviews[0].sizeThatFits(ProposedViewSize(width: width, height: nil))
            let bottom = subviews[2].sizeThatFits(ProposedViewSize(width: width, height: nil))
            return CGSize(width: width, height: top.height + 1 + bottom.height)
        }
        let leftWidth = floor(max(0, width - 1) * leadingRatio)
        let rightWidth = max(0, width - 1 - leftWidth)
        let left = subviews[0].sizeThatFits(ProposedViewSize(width: leftWidth, height: nil))
        let right = subviews[2].sizeThatFits(ProposedViewSize(width: rightWidth, height: nil))
        return CGSize(width: width, height: max(left.height, right.height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 3 else { return }
        if stackVertically || bounds.width < minSplitWidth {
            let topSize = subviews[0].sizeThatFits(ProposedViewSize(width: bounds.width, height: nil))
            let bottomSize = subviews[2].sizeThatFits(ProposedViewSize(width: bounds.width, height: nil))
            subviews[0].place(at: CGPoint(x: bounds.minX, y: bounds.minY),
                              proposal: ProposedViewSize(width: bounds.width, height: topSize.height))
            subviews[1].place(at: CGPoint(x: bounds.minX, y: bounds.minY + topSize.height),
                              proposal: ProposedViewSize(width: bounds.width, height: 1))
            subviews[2].place(at: CGPoint(x: bounds.minX, y: bounds.minY + topSize.height + 1),
                              proposal: ProposedViewSize(width: bounds.width, height: bottomSize.height))
            return
        }
        let leftWidth = floor(max(0, bounds.width - 1) * leadingRatio)
        let rightWidth = max(0, bounds.width - 1 - leftWidth)
        subviews[0].place(at: CGPoint(x: bounds.minX, y: bounds.minY),
                          proposal: ProposedViewSize(width: leftWidth, height: bounds.height))
        subviews[1].place(at: CGPoint(x: bounds.minX + leftWidth, y: bounds.minY),
                          proposal: ProposedViewSize(width: 1, height: bounds.height))
        subviews[2].place(at: CGPoint(x: bounds.minX + leftWidth + 1, y: bounds.minY),
                          proposal: ProposedViewSize(width: rightWidth, height: bounds.height))
    }
}

/// Renders a flat list of card items in a 2-column grid while allowing expanded items to span
/// full width cleanly ("Snap to Half").
struct MobileAdaptiveCardGrid<Item: Identifiable, Content: View>: View {
    let items: [Item]
    let columns: [GridItem]
    var spacing: CGFloat = 10
    let isFullWidth: (Item) -> Bool
    @ViewBuilder let content: (Item) -> Content

    private enum Segment: Identifiable {
        case pairGrid(id: String, items: [Item])
        case fullWidth(Item)

        var id: String {
            switch self {
            case .pairGrid(let id, _): return id
            case .fullWidth(let item): return "full-\(item.id)"
            }
        }
    }

    private var segments: [Segment] {
        var result: [Segment] = []
        var run: [Item] = []
        func flushRun() {
            guard let first = run.first else { return }
            result.append(.pairGrid(id: "grid-\(first.id)", items: run))
            run.removeAll(keepingCapacity: true)
        }
        for item in items {
            if isFullWidth(item) {
                flushRun()
                result.append(.fullWidth(item))
            } else {
                run.append(item)
            }
        }
        flushRun()
        return result
    }

    var body: some View {
        VStack(alignment: .leading, spacing: spacing) {
            ForEach(segments) { segment in
                switch segment {
                case .pairGrid(_, let run):
                    LazyVGrid(columns: columns, alignment: .leading, spacing: spacing) {
                        ForEach(run) { item in
                            content(item)
                        }
                    }
                case .fullWidth(let item):
                    content(item)
                }
            }
        }
    }
}

/// Collapsible nested-chat card shared across Activity, All/Projects/Chats, Studios, and Hubs.
/// Collapsed: standard half-width card with a compact `N nested ▸` pill showing live child badges.
/// Expanded: full-width two-column split card (~44% parent left, ~56% nested chats right).
struct MobileFamilyCard<Header: View, Nested: View>: View {
    @Environment(MobileStore.self) private var store
    @Environment(\.dynamicTypeSize) private var typeSize
    let parentID: UUID
    let childCount: Int
    let expanded: Bool
    var selected: Bool = false
    var cornerRadius: CGFloat = 14
    var borderOpacity: Double = 0.06
    var hasWaitingChild: Bool = false
    var hasWorkingChild: Bool = false
    var hasUnreadChild: Bool = false
    var workingTint: Color = .secondary
    let accessibilityID: String
    let onToggle: () -> Void
    @ViewBuilder let header: () -> Header
    @ViewBuilder let nested: () -> Nested

    private var collapsedStatusSummary: String {
        var parts: [String] = []
        if hasWaitingChild { parts.append("needs you") }
        if hasWorkingChild { parts.append("working") }
        if hasUnreadChild { parts.append("new reply") }
        return parts.isEmpty ? "" : ", " + parts.joined(separator: ", ")
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        Group {
            if expanded {
                SplitCardLayout(leadingRatio: 0.44, minSplitWidth: 280, stackVertically: typeSize.isAccessibilitySize) {
                    VStack(alignment: .leading, spacing: 0) {
                        header()
                        Spacer(minLength: 6)
                        Button {
                            withAnimation(.snappy(duration: 0.22)) { onToggle() }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "chevron.up")
                                    .font(.system(size: 10, weight: .semibold))
                                Text("Collapse (\(childCount))")
                                    .font(.caption2.weight(.semibold))
                                    .lineLimit(1)
                            }
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.primary.opacity(0.06)))
                            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .padding(.horizontal, 9)
                        .padding(.bottom, 9)
                        .accessibilityIdentifier("nested-toggle-\(parentID.uuidString)")
                        .accessibilityLabel("\(childCount) nested chats")
                        .accessibilityValue("Expanded")
                        .accessibilityHint("Collapses nested chats")
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

                    Color.primary.opacity(0.07)

                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            Text("Nested \u{00B7} \(childCount)")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Spacer(minLength: 4)
                            Button {
                                withAnimation(.snappy(duration: 0.22)) { onToggle() }
                            } label: {
                                HStack(spacing: 3) {
                                    Text("Hide")
                                        .font(.caption2.weight(.semibold))
                                    Image(systemName: "chevron.up")
                                        .font(.system(size: 9, weight: .semibold))
                                }
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 3)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Hide nested chats")
                        }
                        nested()
                        Spacer(minLength: 0)
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .background(Color.primary.opacity(0.02))
                }
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    header()
                    Spacer(minLength: 0)
                    Button {
                        withAnimation(.snappy(duration: 0.22)) { onToggle() }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "bubble.left.and.bubble.right")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                            Text("\(childCount) nested")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Spacer(minLength: 4)
                            if hasWaitingChild {
                                Image(systemName: "exclamationmark.circle.fill")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(Color.attention)
                            }
                            if hasWorkingChild {
                                MobileWorkingMark(size: .mini, tint: workingTint)
                            }
                            if hasUnreadChild {
                                Circle()
                                    .fill(Color.blue)
                                    .frame(width: 6, height: 6)
                            }
                            Image(systemName: "chevron.right")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.06)))
                        .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal, 9)
                    .padding(.bottom, 9)
                    .accessibilityIdentifier("nested-toggle-\(parentID.uuidString)")
                    .accessibilityLabel("\(childCount) nested chats\(collapsedStatusSummary)")
                    .accessibilityValue("Collapsed")
                    .accessibilityHint("Expands nested chats")
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: expanded ? nil : .infinity, alignment: .topLeading)
        .background(shape.fill(Color(uiColor: .secondarySystemGroupedBackground)))
        .clipShape(shape)
        .overlay(shape.strokeBorder(selected ? Color.accentColor : Color.primary.opacity(borderOpacity),
                                    lineWidth: selected ? 1.5 : 1))
        .opacity(store.isStale ? 0.3 : 1)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(accessibilityID)
    }
}

/// A worktree, work thread, sidequest, or Sidechat as a row inside its session's card: its name, latest line and state.
struct NestedChatRow: View {
    @Environment(MobileStore.self) private var store
    let chat: Companion.ChatSummary
    let parent: Companion.ChatSummary
    var selected = false
    /// Activity: an unread reply (a blue dot), and its state ("New reply · 13 min. ago").
    var isNew = false
    var status: String? = nil
    /// In a list row, which brings its own insets.
    var compact = false
    var open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: chat.nestedKindIcon)
                    .font(.caption).foregroundStyle(.secondary).frame(width: 16)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(chat.worktreeBranch ?? chat.title).font(.subheadline.weight(.medium)).lineLimit(1)
                    if let subtitle = chat.subtitle {
                        Text(subtitle).font(.caption)
                            .foregroundStyle(chat.isWaitingOnYou ? Color.attention : Color.secondary).lineLimit(1)
                    }
                    if let status { Text(status).font(.caption2).foregroundStyle(.tertiary).lineLimit(1) }
                }
                Spacer(minLength: 0)
                if chat.isWaitingOnYou {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Color.attention)
                        .accessibilityLabel("Waiting on you")
                } else if chat.isRunning {
                    MobileWorkingMark(size: .mini)
                } else if isNew {
                    Circle().fill(.blue).frame(width: 8, height: 8).accessibilityLabel("New reply")
                }
            }
            .padding(.horizontal, compact ? 0 : 12).padding(.vertical, compact ? 4 : 8)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .background(selected ? Color.primary.opacity(0.08) : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(store.isStale ? 0.3 : 1)
        .accessibilityIdentifier("chat-\(chat.id.uuidString)")
        .accessibilityHint("\(chat.nestedShortKind) of \(parent.project ?? parent.title)")
    }
}

/// A chat as a card: its agent, name, latest line and state, sized to sit two to a row.
struct ChatCard: View {
    @Environment(MobileStore.self) private var store
    @State private var thumbnail: UIImage?
    @State private var thumbnailShown: String?
    @State private var projectIcon: UIImage?
    @State private var projectIconShown: String?
    private var thumbnailKey: String { "\(showsThumbnail)|\(chat.thumbnail?.id.uuidString ?? "")|\(chat.thumbnail?.revision ?? "")" }
    private var resolvedProjectIcon: UIImage? {
        if let projectIcon { return projectIcon }
        guard let rev = chat.projectIcon, chat.worktreeBranch == nil else { return nil }
        return store.imageCache.memoryImage(MobileStore.projectIconCacheKey(chat: chat.id, key: rev))
    }
    private var resolvedAgent: Companion.Agent? {
        guard chat.worktreeBranch == nil, let agents = store.latestAgents?.agents else { return nil }
        if let aid = chat.agentID, let match = agents.first(where: { $0.id == aid }) { return match }
        return agents.first(where: { $0.sessionID == chat.id })
    }
    let chat: Companion.ChatSummary
    var showsThumbnail = false
    var selected = false
    var isNew = false
    var activity: String? = nil
    var status: String? = nil
    /// Hub › Space subtitle shown directly below the title on Activity cards (Hub-only).
    var originText: String? = nil
    /// Inside a family card (ChatListView.familyCard), which draws the card around it.
    var embedded = false
    /// Its accessibility name, when not "chat-<id>".
    var identifier: String? = nil
    var open: () -> Void

    static func shortAge(since date: Date, now: Date = Date()) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(date)))
        if seconds < 60 { return "now" }
        let minutes = seconds / 60
        if minutes < 60 { return "\(minutes)m" }
        let hours = minutes / 60
        if hours < 24 { return "\(hours)h" }
        let days = hours / 24
        if days < 28 { return "\(days)d" }
        let weeks = days / 7
        if weeks < 8 { return "\(weeks)w" }
        return "\(max(1, days / 30))mo"
    }

    @ViewBuilder
    private func agentGlyph(size: CGFloat) -> some View {
        if chat.worktreeBranch != nil {
            Image(systemName: "arrow.triangle.branch")
                .font(.system(size: size, weight: .medium))
                .foregroundStyle(.secondary)
        } else if chat.bedrockModel != nil {
            Image(systemName: "cloud.fill")
                .resizable().scaledToFit().frame(width: size, height: size)
                .foregroundStyle(MobileConversationStyle.accent(for: "bedrock"))
        } else {
            Image((Backend(rawValue: chat.backend) ?? .claude).iconName)
                .resizable().scaledToFit().frame(width: size, height: size)
                .foregroundStyle(MobileConversationStyle.accent(for: chat.backend))
        }
    }

    var body: some View {
        Button(action: open) {
            if showsThumbnail { studioCard } else {
            let hasOrigin = !(originText?.isEmpty ?? true)
            let hasBottomMeta = activity != nil || status != nil
            let cardHeight: CGFloat = activity != nil ? 90 : hasOrigin ? 84 : 72
            VStack(alignment: .leading, spacing: hasBottomMeta ? 5 : 8) {
                HStack(alignment: .center, spacing: 6) {
                    if let agent = resolvedAgent {
                        HStack(spacing: 6) {
                            MobileAgentAvatar(agent: agent, size: 22)
                            agentGlyph(size: 14)
                        }
                    } else if let icon = resolvedProjectIcon {
                        HStack(spacing: 6) {
                            Image(uiImage: icon).resizable().scaledToFit()
                                .frame(width: 22, height: 22)
                                .clipShape(RoundedRectangle(cornerRadius: 5.5, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 5.5, style: .continuous).strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))
                            agentGlyph(size: 14)
                        }
                    } else {
                        agentGlyph(size: 20)
                            .frame(height: 22, alignment: .center)
                    }
                    if (store.hosts?.paired.count ?? 0) > 1 { ComputerIcon(store.defaultComputerLabel, displayName: store.computerLabel) }
                    Spacer(minLength: 0)
                    if let queued = chat.queuedCount, queued > 0 {
                        MobileQueuedBadge(count: queued, isRunning: chat.isRunning)
                    }
                    if chat.isWaitingOnYou {
                        Image(systemName: "exclamationmark.circle.fill")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(Color.attention)
                            .accessibilityLabel("Waiting on you")
                    } else if chat.isRunning {
                        MobileWorkingMark(size: .mini).accessibilityLabel("Working")
                    } else if isNew {
                        Circle().fill(.blue).frame(width: 8, height: 8).accessibilityLabel("New reply")
                    } else {
                        Text(Self.shortAge(since: chat.updatedAt))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(chat.worktreeBranch ?? chat.project ?? chat.title)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if let origin = originText, !origin.isEmpty {
                        Text(origin)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                if !embedded, let subagents = chat.activeSubagents, !subagents.isEmpty {
                    MobileSubagentPills(tasks: subagents, backend: chat.displayBackend, stale: store.isStale)
                }
                if hasBottomMeta {
                    if !embedded { Spacer(minLength: 0) }
                    if let activity {
                        ActivityLine(text: activity)
                    } else if let status {
                        Text(status)
                            .font(.caption2)
                            .foregroundStyle(chat.isWaitingOnYou ? Color.attention : .secondary)
                            .lineLimit(1)
                    }
                }
            }
            .padding(.horizontal, 11)
            .padding(.top, 11)
            .padding(.bottom, embedded ? 8 : 12)
            .frame(maxWidth: .infinity, minHeight: embedded ? nil : cardHeight, maxHeight: embedded ? nil : .infinity, alignment: .topLeading)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(embedded ? Color.clear : Color(uiColor: .secondarySystemGroupedBackground)))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(embedded ? Color.clear : selected ? Color.accentColor : Color.primary.opacity(0.06),
                              lineWidth: selected ? 1.5 : 1))
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
        }
        .buttonStyle(.plain)
        .opacity(!embedded && store.isStale ? 0.3 : 1)
        .accessibilityIdentifier(identifier ?? "chat-\(chat.id.uuidString)")
        .modifier(ComputerChatLabel(chat: chat))
        // Restarts on another address too, as a chat's images do (RemoteImage); a picture
        // already showing stays.
        .task(id: "\(thumbnailKey)|\(store.connection?.hosts.first ?? "")") {
            let key = thumbnailKey
            if thumbnail != nil, thumbnailShown == key { return }
            thumbnail = nil
            if showsThumbnail, let file = chat.thumbnail {
                thumbnail = try? await store.thumbnail(file, in: chat.id)
                thumbnailShown = thumbnail == nil ? nil : key
            }
        }
        .task(id: "\(chat.id.uuidString)|\(chat.projectIcon ?? "")|\(store.connection?.hosts.first ?? "")") {
            guard let rev = chat.projectIcon, chat.worktreeBranch == nil else { projectIcon = nil; projectIconShown = nil; return }
            if projectIcon != nil, projectIconShown == rev { return }
            if let loaded = try? await store.projectIcon(rev, in: chat.id) {
                projectIcon = loaded
                projectIconShown = rev
            }
        }
    }

    private var studioCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            Group {
                if let thumbnail {
                    Image(uiImage: thumbnail).resizable().scaledToFit()
                        .accessibilityLabel("Latest image in " + chat.title)
                } else if let agent = resolvedAgent {
                    MobileAgentAvatar(agent: agent, size: 42)
                        .accessibilityHidden(true)
                } else if let icon = resolvedProjectIcon {
                    Image(uiImage: icon).resizable().scaledToFit()
                        .frame(width: 36, height: 36)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .opacity(0.85)
                        .accessibilityHidden(true)
                } else {
                    agentGlyph(size: 32)
                        .opacity(0.35)
                        .accessibilityHidden(true)
                }
            }
            .frame(maxWidth: .infinity).frame(height: 112)
            .background(Color.primary.opacity(0.04))
            .clipped()
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .center, spacing: 5) {
                    if let agent = resolvedAgent {
                        MobileAgentAvatar(agent: agent, size: 16)
                        agentGlyph(size: 11)
                    } else if let icon = resolvedProjectIcon {
                        Image(uiImage: icon).resizable().scaledToFit()
                            .frame(width: 16, height: 16)
                            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 4, style: .continuous).strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))
                        agentGlyph(size: 11)
                    } else {
                        agentGlyph(size: 14)
                    }
                    if (store.hosts?.paired.count ?? 0) > 1 { ComputerIcon(store.defaultComputerLabel, displayName: store.computerLabel) }
                    Spacer(minLength: 0)
                    if let queued = chat.queuedCount, queued > 0 {
                        MobileQueuedBadge(count: queued, isRunning: chat.isRunning)
                    }
                    if chat.isWaitingOnYou {
                        Image(systemName: "exclamationmark.circle.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Color.attention)
                    } else if chat.isRunning {
                        MobileWorkingMark(size: .mini, tint: MobileConversationStyle.accent(for: chat.displayBackend))
                    } else if isNew {
                        Circle().fill(.blue).frame(width: 7, height: 7)
                    } else {
                        Text(Self.shortAge(since: chat.updatedAt))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(height: 16)
                Text(chat.project ?? chat.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if !embedded, let subagents = chat.activeSubagents, !subagents.isEmpty {
                    MobileSubagentPills(tasks: subagents, backend: chat.displayBackend, stale: store.isStale)
                }
            }.padding(9)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(embedded ? Color.clear : Color(uiColor: .secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: embedded ? 0 : 16))
        .overlay(RoundedRectangle(cornerRadius: embedded ? 0 : 16).strokeBorder(embedded ? Color.clear : selected ? Color.accentColor : Color.primary.opacity(0.08)))
        .contentShape(RoundedRectangle(cornerRadius: embedded ? 0 : 16))
    }

}

/// A Studio on the Studios page: its newest picture, its name, how many sessions it has, and
/// how many need you or are working. Tap to see its sessions.
struct StudioIndexCard: View {
    let group: Companion.ChatGroup
    let open: () -> Void
    @Environment(MobileStore.self) private var store
    @State private var cover: UIImage?
    private var coverChat: Companion.ChatSummary? { group.chats.first { $0.thumbnail != nil } }

    var body: some View {
        let waiting = group.chats.filter(\.isWaitingOnYou).count
        let working = group.chats.filter(\.isRunning).count
        Button(action: open) {
            VStack(alignment: .leading, spacing: 0) {
                Color(uiColor: .tertiarySystemFill)
                    .aspectRatio(4 / 3, contentMode: .fit)
                    .overlay {
                        if let cover { Image(uiImage: cover).resizable().scaledToFill() }
                        else { Image(systemName: "paintpalette").font(.title).foregroundStyle(.secondary) }
                    }
                    .clipped()
                VStack(alignment: .leading, spacing: 4) {
                    let sessionCount = group.chats.count { !MobileSidequests.listedWithParent($0, in: group.chats) }
                    let waitingText = "\(waiting) need\(waiting == 1 ? "s" : "") you"
                    Text(group.title).font(.headline).lineLimit(1)
                    Text("\(sessionCount) session\(sessionCount == 1 ? "" : "s")").font(.caption).foregroundStyle(.secondary)
                    if waiting > 0 || working > 0 {
                        HStack(spacing: 8) {
                            if waiting > 0 { Label(waitingText, systemImage: "exclamationmark.circle.fill").foregroundStyle(.orange) }
                            if working > 0 { Label("\(working) working", systemImage: "circle.dotted").foregroundStyle(.secondary) }
                        }
                        .font(.caption2.weight(.medium)).labelStyle(.titleAndIcon).lineLimit(1)
                    }
                }
                .padding(10)
                // Room for the status line on every card, so a row of cards lines up.
                .frame(maxWidth: .infinity, minHeight: 82, maxHeight: 82, alignment: .topLeading)
            }
            .background(Color(uiColor: .secondarySystemGroupedBackground))
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(waiting > 0 ? Color.orange : Color.primary.opacity(0.08), lineWidth: waiting > 0 ? 2 : 1))
            .contentShape(RoundedRectangle(cornerRadius: 14))
        }
        .buttonStyle(.plain)
        .opacity(store.isStale ? 0.3 : 1)
        .accessibilityIdentifier("studio-select-" + group.id)
        .accessibilityLabel("\(group.title), \(group.chats.count) sessions\(waiting > 0 ? ", \(waiting) need you" : "")")
        .task(id: coverChat.map { "\($0.id)|\($0.thumbnail?.id.uuidString ?? "")|\($0.thumbnail?.revision ?? "")" } ?? "") {
            guard let chat = coverChat, let file = chat.thumbnail else { cover = nil; return }
            cover = try? await store.thumbnail(file, in: chat.id)
        }
    }
}

/// A session working, as of the Mac's last answer: a spinner; while the Mac can't be reached,
/// a still grey clock ("last seen working"), so nothing spins on old news.
struct MobileWorkingMark: View {
    @Environment(MobileStore.self) private var store
    var size: ControlSize = .small
    var tint: Color? = nil

    var body: some View {
        if store.isStale {
            Image(systemName: "clock").font(size == .mini ? .caption2 : .footnote).foregroundStyle(Color.metadata)
                .accessibilityLabel("Last seen working")
        } else {
            ProgressView().controlSize(size).tint(tint)
        }
    }
}

/// Trouble reaching the Mac, as a small card: its first sentence as the title, the rest under it,
/// when what's shown was last updated, and Retry.
struct MobileProblemCard: View {
    private let title: String
    private let detail: String
    private let updated: Date?
    private let retry: (() async -> Void)?
    @State private var retrying = false

    /// `updated`: when what's still shown came from the Mac. `retry`: tries again now.
    init(_ problem: String, updated: Date? = nil, retry: (() async -> Void)? = nil) {
        let parts = problem.split(separator: ". ", maxSplits: 1)
        title = String(parts[0]).trimmingCharacters(in: CharacterSet(charactersIn: "."))
        detail = parts.count > 1 ? String(parts[1]) : ""
        self.updated = updated
        self.retry = retry
    }

    /// "Last updated 9:12", or with its day when it isn't today.
    static func lastUpdated(_ date: Date) -> String {
        "Last updated " + (Calendar.current.isDateInToday(date) ? date.formatted(date: .omitted, time: .shortened)
                                                                 : date.formatted(.dateTime.month(.abbreviated).day().hour().minute()))
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: title.hasPrefix("Can't reach") ? "wifi.exclamationmark" : "exclamationmark.triangle").foregroundStyle(.orange).font(.body.weight(.semibold))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.weight(.semibold))
                if !detail.isEmpty { Text(detail).font(.footnote).foregroundStyle(Color.metadata).fixedSize(horizontal: false, vertical: true) }
                if let updated {
                    Text(Self.lastUpdated(updated)).font(.footnote.weight(.medium)).foregroundStyle(Color.metadata)
                        .padding(.top, 2)
                        .accessibilityIdentifier("problem-updated")
                }
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 0)
            if let retry {
                Button {
                    guard !retrying else { return }
                    retrying = true
                    Task { await retry(); retrying = false }
                } label: {
                    if retrying { ProgressView().controlSize(.small).frame(minWidth: 44) } else { Text("Retry").fontWeight(.semibold) }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(retrying)
                .accessibilityLabel(retrying ? "Retrying" : "Retry")
                .accessibilityIdentifier("problem-retry")
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .accessibilityElement(children: .contain)
    }
}

private struct FoldDivisionKey: EnvironmentKey {
    static let defaultValue: CGRect? = nil
}

extension EnvironmentValues {
    /// Active physical fold division rect from the single root-window `SessionDivisionProbe`.
    var foldDivision: CGRect? {
        get { self[FoldDivisionKey.self] }
        set { self[FoldDivisionKey.self] = newValue }
    }
}

/// The active fold in window coordinates. Mounted once at the root window to observe layout
/// and posture changes even when the window's overall size stays unchanged (flat → partially folded).
struct SessionDivisionProbe: UIViewRepresentable {
    @Binding var division: CGRect?

    func makeUIView(context: Context) -> Probe {
        let probe = Probe()
        probe.report = { frame in if division != frame { division = frame } }
        return probe
    }

    func updateUIView(_ probe: Probe, context: Context) {
        probe.report = { frame in if division != frame { division = frame } }
    }

    static func dismantleUIView(_ probe: Probe, coordinator: ()) {
        probe.stop()
    }

    final class Probe: UIView {
        var report: (CGRect?) -> Void = { _ in }
        private var timer: Timer?
        private var lastValue: CGRect?
        private var hasReported = false

        func stop() {
            timer?.invalidate()
            timer = nil
        }

        deinit {
            timer?.invalidate()
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            stop()
            guard window != nil else { return }
            check()
            // Only iOS 27.1+ reports live foldable division regions; avoid polling on other devices.
            if #available(iOS 27.1, *) {
                let t = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard MobileAppState.shared.isActive else { return }
                        self?.check()
                    }
                }
                t.tolerance = 0.25
                timer = t
            }
        }

        override func layoutSubviews() { super.layoutSubviews(); check() }

        private func check() {
            var frame: CGRect?
            var margins = UIEdgeInsets.zero
            if #available(iOS 27.1, *), let region = reservedRegions(kind: .division).first(where: \.isActive) {
                frame = region.frame
                margins = region.margins
            }
            #if DEBUG
            // Native iPad fixture: simulate the region the real Duo reports while bent.
            // Fractions are deliberately asymmetric in the regression to catch a fixed
            // half-width layout or the old 460-point sidebar cap.
            if let raw = ProcessInfo.processInfo.environment["CHATTERBOX_TEST_SESSION_DIVISION"],
               let fraction = Double(raw), fraction > 0, fraction < 1 {
                let margin = Double(ProcessInfo.processInfo.environment["CHATTERBOX_TEST_SESSION_DIVISION_MARGIN"] ?? "") ?? 0
                frame = CGRect(x: bounds.width * fraction - 6 - margin, y: 0, width: 12 + 2 * margin, height: bounds.height)
                margins = UIEdgeInsets(top: 0, left: margin, bottom: 0, right: margin)
            }
            #endif
            // UIKit includes touch-clearance margins in the region. They are not an
            // empty strip between screens; divide at the physical hinge instead.
            let value = frame.map { $0.inset(by: margins) }
            guard !hasReported || value != lastValue else { return }
            hasReported = true
            lastValue = value
            // Defer the binding write until UIKit has finished its layout callback.
            DispatchQueue.main.async { [weak self] in self?.report(value) }
        }
    }
}

/// Clips horizontally to a pane's width while leaving top and bottom open so navigation bars,
/// scroll views, and the composer's `.bar` background bleed cleanly into the top and bottom safe areas.
struct HorizontalClipShape: Shape {
    func path(in rect: CGRect) -> Path {
        Path(CGRect(x: rect.minX, y: -1000, width: rect.width, height: rect.height + 2000))
    }
}

/// UIKit hands the sidebar's navigation stack the window's whole right inset (the tab bar
/// column on a landscape iPhone Duo, 84 points) though the sidebar is nowhere near that edge,
/// leaving its search field and list short of its divider. This trims the sidebar hosting
/// controller's insets to the part of the window's insets it actually overlaps.
struct SafeAreaToOwnFrame: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> Trimmer { Trimmer() }
    func updateUIViewController(_ controller: Trimmer, context: Context) { controller.trim() }

    final class Trimmer: UIViewController {
        override func viewDidLayoutSubviews() { super.viewDidLayoutSubviews(); trim() }
        override func viewSafeAreaInsetsDidChange() { super.viewSafeAreaInsetsDidChange(); DispatchQueue.main.async { [weak self] in self?.trim() } }

        func trim() {
            // The sidebar's own hosting controller, inside the navigation controller.
            guard let host = parent, let window = host.view.window else { return }
            let frame = host.view.convert(host.view.bounds, to: window)
            let edges = window.safeAreaInsets
            // What the window's insets cover of this frame, on each side.
            let left = max(0, edges.left - frame.minX), right = max(0, edges.right - (window.bounds.width - frame.maxX))
            let added = host.additionalSafeAreaInsets
            let inherited = (left: host.view.safeAreaInsets.left - added.left, right: host.view.safeAreaInsets.right - added.right)
            let wanted = UIEdgeInsets(top: added.top, left: left - inherited.left, bottom: added.bottom, right: right - inherited.right)
            if abs(wanted.left - added.left) > 0.5 || abs(wanted.right - added.right) > 0.5 { host.additionalSafeAreaInsets = wanted }
        }
    }
}

/// Settings, from the ⋯ menu: Notifications, Appearance and Unpair in one place (Shelby,
/// 2026-11-09; Mac Screen, Activity History, Usage and Saved PDFs left the menu).
struct MobileSettingsSheet: View {
    @Environment(MobileStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @AppStorage(MobileAppearance.keyboardButtonKey, store: AppPreferences.defaults)
    private var keyboardButton: MobileAppearance.KeyboardButtonPosition = .right
    @State private var confirmingUnpair = false
    @AppStorage(MobileTalk.enabledKey, store: AppPreferences.defaults) private var voiceEnabled = true
    @AppStorage(SendDelayPreference.enabledKey) private var sendDelayEnabled = false
    @AppStorage(SendDelayPreference.secondsKey) private var sendDelaySeconds = SendDelayPreference.defaultSeconds
    @AppStorage(SendDelayPreference.styleKey) private var sendDelayStyleRaw = SendDelayPreference.defaultStyle.rawValue
    @AppStorage(QueueAnimationPreference.styleKey, store: AppPreferences.defaults) private var queueAnimationStyleRaw = QueueAnimationPreference.defaultStyle.rawValue
    @AppStorage(MobileAppearance.queuedKey, store: AppPreferences.defaults) private var queuedColorID = ReaderStyle.queuedDefault
    @AppStorage(MobileMenuPreferences.itemsKey, store: AppPreferences.defaults) private var menuItemsRaw = MobileMenuPreferences.defaultRaw
    @State private var showPairing = false
    @State private var addingMac = false

    var body: some View {
        NavigationStack {
            List {
                #if CHATTERBOX_RELAY
                if let hosts = store.hosts {
                    Section {
                        if hosts.paired.count > 1 { MobileHostChoices(hosts: hosts, detailed: true) }
                        Button { addingMac = true } label: {
                            Label("Add Mac", systemImage: "plus")
                        }
                        .accessibilityIdentifier("settings-add-mac")
                        .sheet(isPresented: $addingMac) { DevPairing(adding: true).environment(store) }
                    } header: {
                        Text("Macs")
                    } footer: {
                        Text(hosts.paired.count > 1
                             ? "All paired Macs stay connected simultaneously. Tap a Mac to inspect its connection settings or unpair it."
                             : "Add another Mac to stay connected to both at the same time.")
                    }
                }
                #endif
                if store.connection != nil {
                    Section {
                        LabeledContent("Connected to", value: store.computerFullDisplayName)
                        #if CHATTERBOX_RELAY
                        if !store.encryptedConnection {
                            Button { showPairing = true } label: {
                                Label("Pair securely", systemImage: "qrcode.viewfinder")
                            }
                            .sheet(isPresented: $showPairing) { DevPairing(upgrade: true).environment(store) }
                        } else {
                        LabeledContent("Last connection", value: store.activeRoute ?? "Checking…")
                            .accessibilityIdentifier("dev-route-" + (store.activeRoute ?? "waiting"))
                        Label("End-to-end encrypted", systemImage: "lock.shield")
                        Toggle("Use local relay only", isOn: Binding(get: { store.relayOnly }, set: { store.selectRelay($0) }))
                            .accessibilityIdentifier("dev-relay-only")
                        if store.hasInternetRelay {
                            Toggle("Use internet relay only", isOn: Binding(get: { store.internetOnly }, set: { store.selectRelay($0, internet: true) }))
                                .accessibilityIdentifier("internet-relay-only")
                            Text("Leave both off to try your local network first and use the internet relay when away.")
                                .font(.caption).foregroundStyle(.secondary)
                        } else {
                            Text("Test the relay on this Wi-Fi. Turn this off to prefer a direct connection.").font(.caption).foregroundStyle(.secondary)
                        }
                        }
                        #endif
                    }
                }
                Section {
                    NavigationLink { MobileNotificationSettings().environment(store) } label: { Label("Notifications", systemImage: "bell") }
                    NavigationLink { MobileAppearanceSettings(embedded: true) } label: { Label("Appearance", systemImage: "paintbrush") }
                    NavigationLink { MobileSecretsView().environment(store) } label: { Label("Secrets", systemImage: "key") }
                        .accessibilityIdentifier("settings-secrets")
                }
                if let hosts = store.hosts, !hosts.paired.isEmpty {
                    Section {
                        ForEach(hosts.paired, id: \.computerKey) { mac in
                            VStack(alignment: .leading, spacing: 8) {
                                ComputerIconPicker(mac.defaultComputerLabel, displayName: mac.computerLabel)
                                LabeledContent("Nickname") {
                                    ComputerNicknameField(
                                        storageKey: mac.computerKey,
                                        fallbackName: mac.defaultComputerLabel,
                                        identifierKey: mac.defaultComputerLabel
                                    )
                                    .multilineTextAlignment(.trailing)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    } header: {
                        Text("Computers")
                    } footer: {
                        Text("Give each connected computer a nickname and icon. Leave a nickname blank to use its default name.")
                    }
                }
                Section {
                    NavigationLink { MobileMenuCustomizationView() } label: {
                        LabeledContent {
                            Text("\(MobileMenuPreferences.enabledSet(from: menuItemsRaw).count + 1) items")
                                .foregroundStyle(.secondary)
                        } label: {
                            Label("⋯ Menu Items", systemImage: "ellipsis.circle")
                        }
                    }
                    .accessibilityIdentifier("settings-menu-items")
                } header: {
                    Text("Menu")
                } footer: {
                    // Shake to Screenshot is gone (Shelby, 2026-12-08: it didn't work for her); Feedback in the menu does it.
                    Text("Choose which items appear in the ⋯ menu.")
                }
                Section {
                    Picker("Hide Keyboard Button", selection: $keyboardButton) {
                        Text("Left").tag(MobileAppearance.KeyboardButtonPosition.left)
                        Text("Right").tag(MobileAppearance.KeyboardButtonPosition.right)
                        Text("None").tag(MobileAppearance.KeyboardButtonPosition.none)
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("settings-hide-keyboard-button")
                } header: {
                    Text("Hide Keyboard Button")
                } footer: {
                    Text("You can also scroll the conversation to dismiss the keyboard.")
                }
                Section {
                    Toggle("Talk and Read aloud", isOn: $voiceEnabled).accessibilityIdentifier("settings-voice")
                } header: {
                    Text("Voice")
                } footer: {
                    Text("Hold the microphone in the message box to talk, or tap it to start and stop. Your words go in the box for you to send, and what you say stays on this phone. Read aloud, under each reply, uses your Mac's voice when voice is installed there, and the iPhone's when it isn't or the Mac is out of reach.")
                }
                Section {
                    Toggle("Delay sending prompts", isOn: $sendDelayEnabled)
                    if sendDelayEnabled {
                        let chosenStyle = SendDelayPreference.style(for: sendDelayStyleRaw)
                        Stepper("Wait \(sendDelaySeconds)s before sending", value: $sendDelaySeconds, in: SendDelayPreference.range)
                        Picker("Countdown style", selection: $sendDelayStyleRaw) {
                            ForEach(SendDelayStyle.allCases) { style in
                                Text(style.label).tag(style.rawValue)
                            }
                        }
                        VStack(alignment: .leading, spacing: 6) {
                            Text(chosenStyle.summary)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            SendDelayStylePreview(
                                style: chosenStyle,
                                durationSeconds: sendDelaySeconds,
                                bubbleColor: MobileConversationStyle.bubble(for: "claude"),
                                fillOpacity: 1.0,
                                cornerRadius: 20,
                                solidBubble: true
                            )
                        }
                        .padding(.vertical, 2)
                    }
                    let chosenQueueStyle = QueueAnimationPreference.style(for: queueAnimationStyleRaw)
                    Picker("Queue animation", selection: $queueAnimationStyleRaw) {
                        ForEach(QueueAnimationStyle.allCases) { style in
                            Text(style.label).tag(style.rawValue)
                        }
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Text(chosenQueueStyle.summary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        QueueAnimationStylePreview(
                            style: chosenQueueStyle,
                            accent: ReaderStyle.bubbleColor(queuedColorID)
                        )
                    }
                    .padding(.vertical, 2)
                } header: {
                    Text("Sending")
                } footer: {
                    Text("Delay sending holds each prompt briefly to combine or edit; Queue animation shows visual feedback when adding a prompt to the queue.")
                }
                Section {
                    NavigationLink {
                        MobileWhatsNew().environment(store).navigationTitle("What's New").navigationBarTitleDisplayMode(.inline)
                    } label: {
                        let versions = DeviceVersion.summary(DeviceVersion.phoneAndMacs(store))
                        let attention = versions.state == .behind || versions.state == .reopen
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("What's New")
                                Text(attention ? versions.text : "Version \(AppVersion.current.text)")
                                    .font(.caption).foregroundStyle(attention ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                            }
                        } icon: { Image(systemName: "sparkles") }
                    }
                        .accessibilityIdentifier("settings-whats-new")
                }
                Section {
                    Button("Unpair This \(UIDevice.current.model)", role: .destructive) { confirmingUnpair = true }
                        .accessibilityIdentifier("settings-unpair")
                } footer: {
                    Text("Unpairing forgets this Mac on this \(UIDevice.current.model). Pair again with a new code from the Mac.")
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .confirmationDialog("Unpair from \(store.connection?.macName ?? "this Mac")?", isPresented: $confirmingUnpair, titleVisibility: .visible) {
                Button("Unpair", role: .destructive) { dismiss(); store.forget() }
                Button("Cancel", role: .cancel) {}
            }
        }
    }
}

/// Lets you choose which shortcuts appear in the mobile ⋯ menu.
struct MobileMenuCustomizationView: View {
    @AppStorage(MobileMenuPreferences.itemsKey, store: AppPreferences.defaults) private var menuItemsRaw = MobileMenuPreferences.defaultRaw

    private var enabled: Set<MobileMenuOption> {
        MobileMenuPreferences.enabledSet(from: menuItemsRaw)
    }

    private func binding(for option: MobileMenuOption) -> Binding<Bool> {
        Binding(
            get: { enabled.contains(option) },
            set: { on in
                var next = enabled
                if on { next.insert(option) } else { next.remove(option) }
                menuItemsRaw = MobileMenuPreferences.encode(next)
            }
        )
    }

    var body: some View {
        List {
            Section {
                ForEach(MobileMenuOption.allCases) { option in
                    Toggle(isOn: binding(for: option)) {
                        Label(option.title, systemImage: option.systemImage)
                    }
                    .accessibilityIdentifier("menu-option-\(option.rawValue)")
                }
                HStack {
                    Label("Settings", systemImage: "gearshape")
                    Spacer()
                    Text("Always shown")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .foregroundStyle(.secondary)
            } footer: {
                Text("Controls what appears in the ⋯ menu on session lists and the open Duo rail. Settings always stays available.")
            }
            if menuItemsRaw != MobileMenuPreferences.defaultRaw {
                Section {
                    Button("Reset to Defaults") {
                        menuItemsRaw = MobileMenuPreferences.defaultRaw
                    }
                    .accessibilityIdentifier("menu-options-reset")
                }
            }
        }
        .navigationTitle("⋯ Menu Items")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Flame and turn count beside it (a Label in a sidebar list puts the icon in
/// a wide column of its own).
struct ActivityLine: View {
    let text: String
    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: "flame")
            Text(text).monospacedDigit()
        }
        .font(.caption2)
        .foregroundStyle(.orange)
        .accessibilityElement(children: .combine)
    }
}

/// Compact top-right queued prompt pill on cards and rows, styled with the Queued Messages
/// color chosen in Appearance (stronger fill and outline once the turn finishes and prompts are ready).
struct MobileQueuedBadge: View {
    let count: Int
    let isRunning: Bool
    @AppStorage(MobileAppearance.queuedKey, store: AppPreferences.defaults) private var queuedColorID = ReaderStyle.queuedDefault
    private var tint: Color { ReaderStyle.bubbleColor(queuedColorID) }
    var body: some View {
        HStack(spacing: 2.5) {
            Image(systemName: "clock")
                .font(.system(size: 9, weight: .bold))
            Text("\(count)")
                .font(.system(size: 10.5, weight: .bold).monospacedDigit())
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(tint.opacity(isRunning ? 0.16 : 0.26), in: Capsule())
        .overlay(Capsule().strokeBorder(tint.opacity(isRunning ? 0 : 0.55), lineWidth: 1))
        .fixedSize()
        .accessibilityLabel("\(count) queued prompt\(count == 1 ? "" : "s")\(isRunning ? "" : ", ready to send")")
        .accessibilityIdentifier("card-queued-badge")
    }
}

/// Archived sessions, newest first, searchable: tap one to open it (its menu has Unarchive),
/// or swipe to unarchive it here.
struct MobileArchivedSheet: View {
    let pick: (Companion.ChatSummary) -> Void
    @Environment(MobileStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    @State private var chats: [Companion.ChatSummary]?
    @State private var problem: String?

    var body: some View {
        NavigationStack {
            List {
                if let problem {
                    Text(problem).font(.callout).foregroundStyle(.secondary)
                } else if let chats, chats.isEmpty {
                    Text(search.isEmpty ? "No archived sessions." : "No archived sessions match.").foregroundStyle(.secondary)
                }
                ForEach(chats ?? []) { chat in
                    ChatRow(chat: chat) { pick(chat); dismiss() }
                        .swipeActions(edge: .trailing) {
                            Button { unarchive(chat) } label: { Label("Unarchive", systemImage: "tray.and.arrow.up") }.tint(.blue)
                        }
                }
            }
            .overlay { if chats == nil, problem == nil { ProgressView() } }
            .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search archived")
            .navigationTitle("Archived")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .task(id: search) {
                if !search.isEmpty { try? await Task.sleep(for: .milliseconds(300)) }
                guard !Task.isCancelled else { return }
                do { chats = try await store.archivedChats(matching: search); problem = nil }
                catch { if !Task.isCancelled { problem = "Couldn't load archived sessions: \(error.localizedDescription)" } }
            }
        }
        .accessibilityIdentifier("archived-sheet")
    }

    private func unarchive(_ chat: Companion.ChatSummary) {
        Task {
            _ = try? await store.setArchived(false, chat: chat.id)
            chats?.removeAll { $0.id == chat.id }
            await store.loadChats()
        }
    }
}


/// The list's search: on a wide screen a field of our own across the top of the column;
/// otherwise iOS's search drawer under the title.
struct ListSearch: ViewModifier {
    let wide: Bool
    @Binding var text: String
    let prompt: String
    var trailing: AnyView? = nil

    func body(content: Content) -> some View {
        // Always place the search field inside the list itself (\.listSearchField) so it aligns
        // cleanly with the cards' left and right edges (including beside the Duo's side rail).
        content.environment(\.listSearchField, AnyView(
            HStack(spacing: 8) {
                ListSearchField(text: $text, prompt: prompt)
                if let trailing { trailing }
            }
        ))
    }
}

/// Compact menu button placed to the right of the search field when multiple Macs are paired,
/// letting the user filter between All Macs and any individual Mac.
struct ComputerFilterButton: View {
    @Bindable var hosts: MobileHosts

    private var selectedMac: MobileStore? {
        guard !hosts.chatComputerFilter.isEmpty else { return nil }
        return hosts.paired.first { $0.computerKey == hosts.chatComputerFilter }
    }

    private func symbol(for mac: MobileStore) -> String {
        UserDefaults.standard.string(forKey: "chatMachineIcon." + mac.defaultComputerLabel)
            ?? ComputerSymbols.standard(mac.defaultComputerLabel)
    }

    var body: some View {
        let active = selectedMac
        Menu {
            Picker("Filter by Mac", selection: $hosts.chatComputerFilter) {
                Text("All").tag("")
                ForEach(hosts.paired, id: \.computerKey) { mac in
                    Label(mac.computerLabel, systemImage: symbol(for: mac))
                        .tag(mac.computerKey)
                }
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "line.3.horizontal.decrease")
                    .font(.system(size: 14, weight: .medium))
                if let active {
                    Text(active.computerLabel)
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                }
            }
            .foregroundStyle(active != nil ? Color.accentColor : Color.secondary)
            .padding(.horizontal, active != nil ? 12 : 11)
            .padding(.vertical, 9)
            .frame(minWidth: 38, minHeight: 38)
            .background(
                Capsule().fill(
                    active != nil
                        ? Color.accentColor.opacity(0.16)
                        : Color(uiColor: .tertiarySystemFill)
                )
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Filter by Mac")
        .accessibilityValue(active?.computerLabel ?? "All")
        .accessibilityIdentifier("chat-computers")
    }
}

/// The list's search field: a capsule aligned to the exact width of the cards below it.
struct ListSearchField: View {
    @Binding var text: String
    let prompt: String

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField(prompt, text: $text)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .accessibilityIdentifier("list-search")
            if !text.isEmpty {
                Button { text = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear text")
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
        .background(Capsule().fill(Color(uiColor: .tertiarySystemFill)))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("list-search-bar")
    }
}

struct WideListHeader<Header: View>: ViewModifier {
    let on: Bool
    @ViewBuilder var header: Header

    func body(content: Content) -> some View {
        if on {
            content
                .toolbar(.hidden, for: .navigationBar)
                .safeAreaInset(edge: .top, spacing: 0) {
                    header
                        .padding(.horizontal, 16)
                        .frame(height: ChatListView.conversationBarHeight)
                        .frame(maxWidth: .infinity)
                        // Solid, so the list scrolling under it doesn't show through.
                        .background(Color(uiColor: .systemBackground))
                }
        } else {
            content
        }
    }
}

/// List or cards: two small buttons, the chosen one filled.
struct ListLayoutToggle: View {
    @Binding var cards: Bool

    var body: some View {
        HStack(spacing: 2) {
            option(false, "list.bullet", "Show as List")
            option(true, "square.grid.2x2", "Show as Cards")
        }
        .padding(3)
        .background(Capsule().fill(Color(uiColor: .tertiarySystemFill)))
    }

    private func option(_ value: Bool, _ symbol: String, _ label: String) -> some View {
        Button { withAnimation(.easeOut(duration: 0.2)) { cards = value } } label: {
            Image(systemName: symbol)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(cards == value ? Color.white : .secondary)
                .frame(width: 34, height: 28)
                .background(Capsule().fill(cards == value ? Color.accentColor : .clear))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityAddTraits(cards == value ? .isSelected : [])
        .accessibilityIdentifier(value ? "layout-cards" : "layout-list")
    }
}

#if CHATTERBOX_RELAY
/// The same list is available in Settings and the connection menu.
struct MobileHostChoices: View {
    let hosts: MobileHosts
    var detailed = false

    private func connectionSummary(for mac: MobileStore) -> (text: String, online: Bool) {
        if mac.problem != nil { return ("Offline", false) }
        if !mac.hasRefreshedChats { return ("Connecting…", false) }
        if let route = mac.activeRoute, !route.isEmpty { return ("Connected · \(route)", true) }
        return ("Connected", true)
    }

    var body: some View {
        ForEach(hosts.paired, id: \.hostID) { mac in
            let selected = mac === hosts.active
            let name = mac.computerFullDisplayName
            Button { hosts.select(mac) } label: {
                if detailed {
                    let status = connectionSummary(for: mac)
                    HStack(spacing: 10) {
                        ComputerIcon(mac.defaultComputerLabel, displayName: mac.computerLabel)
                            .foregroundStyle(.secondary)
                            .frame(width: 22)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(name).foregroundStyle(.primary)
                            HStack(spacing: 5) {
                                Circle()
                                    .fill(status.online ? Color.green : Color.secondary.opacity(0.5))
                                    .frame(width: 7, height: 7)
                                Text(status.text)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        if selected {
                            Image(systemName: "checkmark")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(Color.accentColor)
                        }
                    }
                    .contentShape(Rectangle())
                } else {
                    Label(name, systemImage: selected ? "checkmark" : "desktopcomputer")
                }
            }
            .tint(.primary)
            .accessibilityLabel(name)
            .accessibilityIdentifier(selected ? "current-mac" : "switch-mac")
            .accessibilityAddTraits(selected ? .isSelected : [])
        }
    }
}
#endif

private struct ComputerChatLabel: ViewModifier {
    @Environment(MobileStore.self) private var store
    let chat: Companion.ChatSummary

    func body(content: Content) -> some View {
        if (store.hosts?.paired.count ?? 0) > 1 {
            content.accessibilityLabel((chat.worktreeBranch ?? chat.project ?? chat.title) + ", " + store.computerLabel)
        } else {
            content
        }
    }
}
