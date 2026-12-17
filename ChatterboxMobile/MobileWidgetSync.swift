import Foundation
import WidgetKit

/// Keeps activity and account limits together in the widget's shared snapshot.
@MainActor
enum MobileWidgetSync {
    private static var lastList: Companion.ChatList?
    private static var lastMac = ""
    private static var lastUsage = WidgetSnapshot.load().usage
    private static var lastSaved: WidgetSnapshot?
    private static let writeQueue = DispatchQueue(label: "com.shelbyklein.chatterbox.widget-sync", qos: .utility)
    private static var pendingWork: DispatchWorkItem?
    /// Debounce interval for normal background writes; tests set this to `0` for synchronous checks.
    static var debounceInterval: TimeInterval = 1.5

    static func updateUsage(_ usage: Companion.Usage, at date: Date) {
        func windows(_ source: [Companion.Usage.Window]) -> [WidgetSnapshot.Usage.Window] {
            source.map { .init(label: $0.label, fraction: $0.fraction, resetsAt: $0.resetsAt) }
        }
        // EasyCLIProxy's accounts are gone (2026-12-09): the widget shows the limits chats report.
        let syncedAt = Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded(.down))
        lastUsage = .init(syncedAt: syncedAt, claude: windows(usage.claude), codex: windows(usage.codex))
        refresh()
    }

    static func clear() {
        lastList = nil
        lastMac = ""
        lastUsage = nil
        lastSaved = .empty
        pendingWork?.cancel()
        pendingWork = nil
        if debounceInterval <= 0 {
            if WidgetSnapshot.empty.save() { WidgetCenter.shared.reloadAllTimelines() }
        } else {
            writeQueue.async {
                if WidgetSnapshot.empty.save() {
                    DispatchQueue.main.async { WidgetCenter.shared.reloadAllTimelines() }
                }
            }
        }
    }

    static func update(_ list: Companion.ChatList?, macName: String) {
        guard let list else { return }
        lastList = list
        lastMac = macName
        refresh()
    }

    /// After you open a chat, so it leaves New replies on the widget too.
    static func refresh() {
        guard let list = lastList else { return }
        let chats = list.groups.flatMap(\.chats)
        func item(_ chat: Companion.ChatSummary, _ date: Date) -> WidgetSnapshot.Item {
            .init(chatID: chat.id, title: chat.title, detail: chat.subtitle, backend: chat.backend, date: date)
        }
        var seen = Set<UUID>()
        let waiting = chats.filter { $0.isWaitingOnYou && seen.insert($0.id).inserted }.map { item($0, $0.updatedAt) }
        let replies = MobileSeenReplies.shared.newest(in: list.activity ?? [], limit: 6).compactMap { reply in
            chats.first { $0.id == reply.chatID && !seen.contains($0.id) }.map { item($0, reply.endedAt) }
        }
        replies.forEach { seen.insert($0.chatID) }
        let working = chats.filter { $0.isRunning && seen.insert($0.id).inserted }.map { item($0, $0.updatedAt) }
        let snapshot = WidgetSnapshot(updatedAt: Date(), macName: lastMac, waiting: waiting, newReplies: replies, working: working, usage: lastUsage)
        if var previous = lastSaved {
            previous.updatedAt = snapshot.updatedAt
            if previous == snapshot { return }
        }
        lastSaved = snapshot
        pendingWork?.cancel()
        if debounceInterval <= 0 {
            pendingWork = nil
            if snapshot.save() { WidgetCenter.shared.reloadAllTimelines() }
            return
        }
        let work = DispatchWorkItem {
            if snapshot.save() {
                DispatchQueue.main.async { WidgetCenter.shared.reloadAllTimelines() }
            }
        }
        pendingWork = work
        writeQueue.asyncAfter(deadline: .now() + debounceInterval, execute: work)
    }
}
