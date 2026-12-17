import AppKit
import SwiftUI

/// Chatterbox in the menu bar: an icon that shows when a chat waits on you or has a new
/// reply, and a panel listing them, the chats working now and recent ones. Click one to open
/// it in the main window. Settings → Behavior turns it off.
struct MenuBarLabel: View {
    let model: AppModel

    var body: some View {
        let state = Attention.shared.currentMenuBarState(for: model)
        let waiting = state.waiting
        let replies = state.replies
        let working = state.working
        let name = Flavor.current.appName
        let icon = Image(systemName: waiting ? "exclamationmark.bubble.fill"
              : replies ? "bubble.left.and.bubble.right.fill"
              : working ? "ellipsis.bubble" : "bubble.left.and.bubble.right")
        // Chatterbox Dev's icon says so, beside the real one's.
        Group {
            if Flavor.current.isDev { HStack(spacing: 2) { icon; Text("DEV") } } else { icon }
        }
            .accessibilityLabel(waiting ? "\(name): a session is waiting on you" : replies ? "\(name): new replies" : working ? "\(name): working" : name)
    }
}

struct MenuBarPanel: View {
    let model: AppModel

    /// Waiting on you; a work thread waiting shows as its front thread (Attention.activityFinished).
    private var waitingThreads: [ChatSession] {
        var waiting = model.activeSessions.filter { $0.isWaitingOnYou && ($0.record.workOf == nil || model.isAgentWork($0)) }
        for work in Attention.shared.workNeedingYou(in: model) {
            if let front = model.activeSessions.first(where: { $0.id == work.record.workOf }), !waiting.contains(where: { $0 === front }) { waiting.append(front) }
        }
        return waiting
    }
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismiss) private var dismiss
    private let appearance = ReaderStyleSettings()

    var body: some View {
        let waiting = waitingThreads
        let replies = Attention.shared.activityFinished(in: model).filter { !$0.isWaitingOnYou }
        let working = Attention.shared.activityWorking(in: model).filter { !$0.isWaitingOnYou }
        let recent = Array(Attention.shared.recentChats(in: model).filter { !$0.isWaitingOnYou && $0.hasMessages }.prefix(5))
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(Flavor.current.appName).font(.headline)
                Spacer()
                Button { newChat() } label: { Image(systemName: "square.and.pencil") }
                    .buttonStyle(.borderless).help("New Chat")
            }
            // How hard the Mac is working, and what Chatterbox holds back (click for the readings).
            MacPressureBadge(alwaysLabelled: true).padding(.horizontal, -6)
            if waiting.isEmpty && replies.isEmpty && working.isEmpty && recent.isEmpty {
                Label("All caught up", systemImage: "checkmark.circle").font(.callout).foregroundStyle(.secondary)
            }
            section("Waiting on you", waiting) { Circle().fill(.yellow).frame(width: 7, height: 7) }
            section("Working", working) { session in
                ActivitySpinner(color: appearance.style.agentColor(for: session)).frame(width: 11, height: 11)
            }
            section("New replies", replies) { Circle().fill(.blue).frame(width: 7, height: 7) }
            section("Recent", recent) { Image(systemName: "clock").font(.caption2).foregroundStyle(.tertiary) }
            Divider()
            HStack {
                Button("Open Chatterbox") { reveal() }
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }
            }
            .buttonStyle(.borderless)
        }
        .padding(14)
        .frame(width: 300)
        .environment(\.readerStyle, appearance.style)
    }

    @ViewBuilder
    private func section<Mark: View>(_ title: String, _ chats: [ChatSession], @ViewBuilder mark: @escaping (ChatSession) -> Mark) -> some View {
        if !chats.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                ForEach(chats.prefix(8)) { session in
                    Button { open(session) } label: {
                        HStack(spacing: 8) {
                            mark(session).frame(width: 12)
                            Text(session.record.projectFolder != nil ? session.projectName : session.title)
                                .lineLimit(1)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(.vertical, 3)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(session.lastActionSummary ?? session.title)
                }
            }
        }
    }

    private func section<Mark: View>(_ title: String, _ chats: [ChatSession], @ViewBuilder mark: @escaping () -> Mark) -> some View {
        section(title, chats) { _ in mark() }
    }

    private func open(_ session: ChatSession) {
        model.showingSettings = false; model.showingHome = false; model.showingActivity = false; model.showingCommandCenter = false
        model.showingAgentsSidebar = session.record.agentID != nil
        model.showingChatsSidebar = session.record.agentID == nil && session.record.projectFolder == nil && session.record.studioID == nil
        model.selectedID = session.id
        Attention.shared.markSeen(session.id)
        reveal()
    }

    private func newChat() {
        model.askNewChat()
        reveal()
    }

    private func reveal() {
        dismiss()
        NSApp.activate()
        if let window = model.mainChatWindow, window.isVisible || window.isMiniaturized {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
        } else {
            openWindow(id: "main")
        }
    }
}
