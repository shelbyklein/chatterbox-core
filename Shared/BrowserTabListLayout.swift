import Foundation

/// How the Agent Browser lists its tabs, on the Mac and the phone alike (Shelby, 2026-12-08: "I'm
/// only really focused on the tabs the agent needs"). The chat you're in comes first and open;
/// another chat's tabs stay closed unless one of them is showing; tabs no chat uses and saved
/// groups fold into one closed row at the bottom, open while it holds the tab that's showing.
/// Group colors are gone: they meant nothing to her.
enum BrowserTabListLayout {
    static func isActiveChat(_ group: Companion.BrowserTabGroup, activeSessionID: UUID?) -> Bool {
        guard let sid = activeSessionID?.uuidString.lowercased() else { return false }
        return group.sessionID?.lowercased() == sid
    }

    /// Groups with open tabs, the chat you're in first; the rest keep their order (they don't
    /// jump around as you pick tabs).
    static func ordered(_ groups: [Companion.BrowserTabGroup], activeSessionID: UUID?) -> [Companion.BrowserTabGroup] {
        let live = groups.filter { !$0.tabIDs.isEmpty }
        let mine = live.filter { isActiveChat($0, activeSessionID: activeSessionID) }
        return mine + live.filter { !isActiveChat($0, activeSessionID: activeSessionID) }
    }

    /// Whether a group shows its tabs: as you last left it, or (untouched) when it's the chat
    /// you're in or holds the tab that's showing.
    static func isOpen(_ group: Companion.BrowserTabGroup, activeSessionID: UUID?, selectedTabID: String?, choice: Bool?) -> Bool {
        if let choice { return choice }
        if isActiveChat(group, activeSessionID: activeSessionID) { return true }
        guard let selectedTabID else { return false }
        return group.tabIDs.contains(selectedTabID)
    }

    /// Open tabs no group holds. They go in the fold when any chat has tabs; with none, they're
    /// the whole list and stay out in the open.
    static func looseTabIDs(_ tabIDs: [String], groups: [Companion.BrowserTabGroup]) -> [String] {
        let grouped = Set(groups.flatMap(\.tabIDs))
        return tabIDs.filter { !grouped.contains($0) }
    }

    /// The fold's label, or nil when there's nothing to fold.
    static func foldTitle(otherTabs: Int, savedGroups: Int) -> String? {
        switch (otherTabs > 0, savedGroups > 0) {
        case (true, true): return "Other tabs & saved groups"
        case (true, false): return "Other tabs"
        case (false, true): return "Saved groups"
        case (false, false): return nil
        }
    }

    /// The fold opens by itself only while the tab that's showing is in it.
    static func isFoldOpen(otherTabIDs: [String], selectedTabID: String?, choice: Bool?) -> Bool {
        if let choice { return choice }
        guard let selectedTabID else { return false }
        return otherTabIDs.contains(selectedTabID)
    }
}
