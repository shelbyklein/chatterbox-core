import SwiftUI

/// Sidequests on the phone: a chat hands a task to the other agent (Claude ↔ Codex); the
/// answer comes back to the chat by itself and the sidequest archives itself. They're
/// listed with the chat that started them, never as chats of their own.
extension Companion.ChatSummary {
    var isSidequest: Bool { sidequestOf != nil }
    var isWorktree: Bool { worktreeBranch != nil || worktreeOf != nil }
    var isWorkThread: Bool { workOf != nil }
    /// A delegated thread keeps its handoff link even when filed in another Space.
    var workSpaceLabel: String? {
        guard workOf != nil, hubID != nil, let folder = threadFolder, !folder.isEmpty else { return nil }
        if let spaceName, !spaceName.isEmpty { return spaceName }
        // Older services do not label named Hub subfolders.
        return URL(fileURLWithPath: folder).lastPathComponent
    }

    /// The parent chat ID this session nests under (worktree, work thread, sidequest, or Sidechat).
    // An agent can receive work reports without owning the thread.
    var nestedParentID: UUID? {
        if workOf != nil && sidechatOf == nil { return nil }
        return workOf ?? worktreeOf ?? sidequestOf ?? sidechatOf
    }
    /// Kind-specific SF Symbol for nested child pills and rows.
    var nestedKindIcon: String {
        if isWorktree { return "arrow.triangle.branch" }
        if isWorkThread { return "arrow.turn.down.right" }
        if isSidequest { return "point.topleft.down.to.point.bottomright.curvepath" }
        return "bubble.left.and.bubble.right"
    }
    /// Descriptive label for accessibility and popovers.
    var nestedKindLabel: String {
        if isWorktree { return "Worktree" }
        if isWorkThread { return "Work thread" }
        if isSidequest { return "Sidequest to \(Backend.label(backend))" }
        return "Sidechat"
    }
    /// Short kind name for alerts and accessibility prefixes.
    var nestedShortKind: String {
        if isWorktree { return "Worktree" }
        if isWorkThread { return "Work thread" }
        if isSidequest { return "Sidequest" }
        return "Sidechat"
    }
    var otherAgentLabel: String { (Backend(rawValue: backend) ?? .claude).other.label }
}

enum MobileSidequests {
    /// The open sidequests a chat started, oldest first.
    static func of(_ chat: UUID, in chats: [Companion.ChatSummary]) -> [Companion.ChatSummary] {
        chats.filter { $0.sidequestOf == chat }.sorted { $0.updatedAt < $1.updatedAt }
    }

    /// A sidequest listed with its chat, so not on its own.
    static func listedWithParent(_ chat: Companion.ChatSummary, in chats: [Companion.ChatSummary]) -> Bool {
        guard let parent = chat.sidequestOf else { return false }
        return chats.contains { $0.id == parent }
    }

    /// A sidequest in a few words, for its popover: its title without "Sidequest · ", else the
    /// first sentence of its task, never the whole brief (Shelby, 2026-11-20).
    static func shortTitle(_ quest: Companion.ChatSummary) -> String {
        if let branch = quest.worktreeBranch, !branch.trimmingCharacters(in: .whitespaces).isEmpty { return branch }
        let title = quest.title.hasPrefix("Sidequest · ") ? String(quest.title.dropFirst("Sidequest · ".count)) : quest.title
        if !title.trimmingCharacters(in: .whitespaces).isEmpty, title != "New chat" { return title }
        let task = quest.sidequestTask ?? quest.title
        let sentence = task.split(whereSeparator: { ".!?\n".contains($0) }).first.map(String.init) ?? task
        return sentence.count > 90 ? String(sentence.prefix(88)) + "\u{2026}" : sentence
    }

    /// "Codex is working on: Render four options" in a card's or row's own words.
    static func line(_ quests: [Companion.ChatSummary]) -> String? {
        guard let first = quests.first else { return nil }
        let agent = Backend.label(first.backend)
        let task = first.sidequestTask ?? first.title
        let more = quests.count > 1 ? " +\(quests.count - 1)" : ""
        return (first.isWaitingOnYou ? "\(agent) needs you: " : first.isRunning ? "\(agent): " : "\(agent) finished: ") + task + more
    }
}

/// One sidequest as a compact, tappable row: its status, agent and task.
struct MobileSidequestRow: View {
    let quest: Companion.ChatSummary
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack(spacing: 8) {
                Group {
                    if quest.isWaitingOnYou {
                        Image(systemName: "exclamationmark.circle.fill")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Color.attention)
                    }
                    else if quest.isRunning { ProgressView().controlSize(.mini).tint(MobileConversationStyle.accent(for: quest.backend)) }
                    else { Image(systemName: "checkmark").font(.caption2.weight(.bold)).foregroundStyle(.secondary) }
                }
                .frame(width: 14)
                Image((Backend(rawValue: quest.backend) ?? .codex).iconName).resizable().scaledToFit()
                    .frame(width: 13, height: 13)
                    .foregroundStyle(MobileConversationStyle.accent(for: quest.backend))
                Text(quest.sidequestTask ?? quest.title).font(.caption).lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 10).padding(.vertical, 8)
            .frame(minHeight: 36)
            .background(Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: 10))
            .contentShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Sidequest to \(Backend.label(quest.backend)): \(quest.sidequestTask ?? quest.title)\(quest.isRunning ? ", working" : quest.isWaitingOnYou ? ", needs you" : "")")
    }
}

/// A sidequest as a small icon: its agent, with a mark for its state (a spinner while it
/// works, yellow when it needs you, a check when done). Tapping shows its task, with Open.
struct MobileSidequestIcon: View {
    @Environment(MobileStore.self) private var store
    let quest: Companion.ChatSummary
    var fullWidth = false
    let open: () -> Void
    @State private var showing = false

    private var task: String { quest.worktreeBranch ?? quest.sidequestTask ?? quest.title }
    private var agent: String { Backend.label(quest.backend) }
    /// What it is: worktree, work thread, sidequest to an agent, or Sidechat.
    private var kind: String { quest.nestedKindLabel }
    private var state: String {
        quest.isWaitingOnYou ? "Needs you"
            : quest.isRunning ? "Working"
            : (quest.isSidequest && quest.sidequestReturned == true) ? "Finished"
            : "Ready"
    }

    var body: some View {
        Button { showing = true } label: {
            if fullWidth {
                HStack(spacing: 6) {
                    Image(systemName: quest.nestedKindIcon)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(MobileConversationStyle.accent(for: quest.displayBackend))
                    Text(MobileSidequests.shortTitle(quest))
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if quest.isWaitingOnYou {
                        Image(systemName: "exclamationmark.circle.fill")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Color.attention)
                    } else if quest.isRunning {
                        ProgressView().controlSize(.mini).tint(MobileConversationStyle.accent(for: quest.displayBackend))
                            .scaleEffect(0.65)
                            .frame(width: 12, height: 12)
                    } else if quest.isSidequest && quest.sidequestReturned == true {
                        Image(systemName: "checkmark.circle.fill").font(.system(size: 10)).foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            } else {
                Image((Backend(rawValue: quest.backend) ?? .codex).iconName).resizable().scaledToFit()
                    .frame(width: 16, height: 16)
                    .foregroundStyle(MobileConversationStyle.accent(for: quest.backend))
                    .opacity(quest.isRunning || quest.isWaitingOnYou ? 1 : 0.6)
                    .frame(width: 38, height: 32)
                    .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
                    .overlay(alignment: .topTrailing) {
                        Group {
                            if quest.isWaitingOnYou {
                                Image(systemName: "exclamationmark.circle.fill")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(Color.attention)
                            }
                            else if quest.isRunning { ProgressView().controlSize(.mini).tint(MobileConversationStyle.accent(for: quest.backend)).scaleEffect(0.7) }
                            else { Image(systemName: "checkmark.circle.fill").font(.system(size: 10)).foregroundStyle(.secondary) }
                        }
                        .offset(x: 2, y: -2)
                    }
                    .padding(.top, 3).padding(.trailing, 3)
                    .contentShape(Rectangle())
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(kind): \(task)\(quest.isRunning ? ", working" : quest.isWaitingOnYou ? ", needs you" : "")")
        .accessibilityIdentifier("sidequest-icon-" + quest.id.uuidString)
        .accessibilityAction(named: "Open") { open() }
        .popover(isPresented: $showing) {
            VStack(alignment: .leading, spacing: 10) {
                Text(MobileSidequests.shortTitle(quest)).font(.subheadline.weight(.semibold)).lineLimit(2)
                Text("\(agent) · \(state)").font(.caption).foregroundStyle(.secondary)
                QuestBubbleActions(openID: "sidequest-open", confirmsDelete: true,
                    deleteSubject: quest.nestedShortKind.lowercased(),
                    open: { showing = false; open() },
                    archive: { showing = false; Task { _ = try? await store.setArchived(true, chat: quest.id); await store.loadChats() } },
                    delete: { showing = false; Task { try? await store.deleteChat(quest.id); await store.loadChats() } })
            }
            .padding(14)
            .frame(width: 260)
            .presentationCompactAdaptation(.popover)
        }
    }
}

/// A chat's sidequests (and Sidechats, work threads) as compact full-width rows inside cards,
/// or compact icons in a horizontal strip above a chat.
struct MobileSidequestIcons: View {
    let quests: [Companion.ChatSummary]
    var fullWidth = false
    let open: (Companion.ChatSummary) -> Void

    var body: some View {
        if fullWidth {
            VStack(alignment: .leading, spacing: 5) {
                ForEach(quests) { quest in MobileSidequestIcon(quest: quest, fullWidth: true) { open(quest) } }
            }
        } else {
            AboutFlow(spacing: 6) {
                ForEach(quests) { quest in MobileSidequestIcon(quest: quest) { open(quest) } }
            }
        }
    }
}

/// Above a chat's transcript: the sidequests it started; inside a sidequest, where it reports.
struct MobileSidequestStrip: View {
    let summary: Companion.ChatSummary
    let chats: [Companion.ChatSummary]
    let open: (Companion.ChatSummary) -> Void
    let end: () -> Void

    var body: some View {
        if summary.isSidequest {
            let parent = chats.first { $0.id == summary.sidequestOf }
            HStack(spacing: 8) {
                Image(systemName: "point.topleft.down.to.point.bottomright.curvepath")
                Text(summary.sidequestReturned == true ? "Reported back to \u{201C}\(parent?.title ?? "its chat")\u{201D}."
                     : "Sidequest from \u{201C}\(parent?.title ?? "another chat")\u{201D}. The answer goes back when it finishes.")
                    .font(.caption).lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let parent { Button("Open Session") { open(parent) }.font(.caption.weight(.semibold)) }
                Button("End", role: .destructive, action: end).font(.caption.weight(.semibold))
                    .disabled(summary.isRunning)
                    .accessibilityLabel("End Sidequest")
            }
            .padding(.horizontal, 14).padding(.vertical, 8)
            .background(.bar)
        } else {
            let quests = MobileSidequests.of(summary.id, in: chats)
            if !quests.isEmpty {
                // One row of icons, however many there are; tap one for its task and Open.
                HStack(spacing: 8) {
                    Image(systemName: "point.topleft.down.to.point.bottomright.curvepath")
                        .font(.caption).foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    MobileSidequestIcons(quests: quests, open: open)
                }
                .padding(.horizontal, 12).padding(.vertical, 6)
                .background(.bar)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("sidequest-strip")
            }
        }
    }
}

/// A sidequest bubble's actions, one row of icons: Open, Archive and Delete (Shelby,
/// 2026-11-20). Delete asks first unless the caller already does.
struct QuestBubbleActions: View {
    let openID: String
    var confirmsDelete = true
    var deleteSubject = "sidequest"
    let open: () -> Void
    let archive: () -> Void
    let delete: () -> Void
    @State private var confirming = false

    var body: some View {
        HStack(spacing: 10) {
            Button(action: open) {
                Image(systemName: "arrow.up.right").frame(maxWidth: .infinity, minHeight: 32)
            }
            .buttonStyle(.borderedProminent)
            .accessibilityLabel("Open")
            .accessibilityIdentifier(openID)
            Button(action: archive) {
                Image(systemName: "archivebox").frame(width: 32, height: 32)
            }
            .buttonStyle(.bordered)
            .accessibilityLabel("Archive")
            .accessibilityIdentifier("quest-archive")
            Button(role: .destructive) { if confirmsDelete { confirming = true } else { delete() } } label: {
                Image(systemName: "trash").frame(width: 32, height: 32)
            }
            .buttonStyle(.bordered)
            .accessibilityLabel("Delete")
            .accessibilityIdentifier("quest-delete")
        }
        .font(.body.weight(.semibold))
        .confirmationDialog("Delete this \(deleteSubject)?", isPresented: $confirming, titleVisibility: .visible) {
            Button("Delete", role: .destructive, action: delete)
            Button("Cancel", role: .cancel) {}
        }
    }
}

/// Active subagents running inside a session, shown as compact full-width nested pills on cards
/// matching MobileSidequestIcon(fullWidth: true).
struct MobileSubagentPills: View {
    let tasks: [Companion.BackgroundTask]
    let backend: String
    var stale = false

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(tasks) { task in
                HStack(spacing: 6) {
                    Image(systemName: "person.2")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(MobileConversationStyle.accent(for: backend))
                    Text(task.title)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if !stale {
                        ProgressView().controlSize(.mini).tint(MobileConversationStyle.accent(for: backend))
                            .scaleEffect(0.65)
                            .frame(width: 12, height: 12)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Active subagent: \(task.title)")
            }
        }
    }
}
