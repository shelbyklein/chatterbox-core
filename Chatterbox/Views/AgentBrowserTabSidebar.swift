import AppKit
import SwiftUI

struct AgentBrowserTabSidebar: View {
    @State private var manager: BrowserTabManager.Section?
    @State private var client = AgentBrowserClient.shared
    @AppStorage("agentBrowserScopeOnly") private var sessionOnly = false
    @State private var renamingGroup: Companion.BrowserTabGroup?
    @State private var groupNameDraft = ""
    @State private var creatingGroupForTab: AgentBrowserClient.Tab?
    @State private var showingNewGroupAlert = false
    @State private var newGroupName = ""
    /// Groups opened or closed by hand; untouched ones follow BrowserTabListLayout.isOpen.
    @State private var openChoice: [String: Bool] = [:]
    @State private var foldChoice: Bool?
    var activeSessionID: UUID? = nil
    var activeSessionTitle: String? = nil
    var sessionTitleLookup: ((UUID) -> String?)? = nil
    var defaultProjectFolder: String? = nil
    var defaultStudioID: UUID? = nil
    var availableProjects: [(name: String, folder: String)] = []
    var availableStudios: [(name: String, id: UUID)] = []
    var compact: Bool = false
    var width: CGFloat = 232

    private var activeSessionGroup: Companion.BrowserTabGroup? {
        guard let sid = activeSessionID else { return nil }
        return client.group(forSession: sid)
    }

    private var tabsByID: [String: AgentBrowserClient.Tab] {
        Dictionary(client.tabs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    private var restorableGroups: [Companion.BrowserTabGroup] {
        client.groups.filter { $0.isRestorable }
    }

    var body: some View {
        VStack(spacing: 0) {
            if compact {
                compactHeader
                managementButtons
            } else {
                HStack(spacing: 6) {
                    if activeSessionID != nil {
                        scopeFilterToggle
                    } else {
                        Text("Tabs")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                    }

                    managementButtons
                    if client.isRunning {
                        groupMenuButton
                    }
                }
                .padding(.horizontal, 10)
                .frame(height: 38)
            }

            Divider()

            ScrollView(.vertical, showsIndicators: false) {
                if compact {
                    VStack(spacing: 6) {
                        if sessionOnly, activeSessionID != nil {
                            compactSessionScopedTabs
                        } else {
                            compactAllGroupedTabs
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                } else {
                    VStack(alignment: .leading, spacing: 10) {
                        if sessionOnly, activeSessionID != nil {
                            sessionScopedTabs
                        } else {
                            allGroupedTabs
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 8)
                }
            }

            if client.isRunning {
                Divider()
                if compact {
                    Button {
                        openContextAwareNewTab()
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 34, height: 34)
                            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .help(sessionOnly ? "New tab in this session's group (⌘T)" : "New tab (⌘T)")
                    .padding(.vertical, 8)
                } else {
                    HStack(spacing: 4) {
                        Button {
                            openContextAwareNewTab()
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "plus")
                                    .font(.system(size: 11, weight: .semibold))
                                Text(sessionOnly ? "New Tab in Session" : "New Tab")
                                    .font(.system(size: 11.5, weight: .medium))
                                Spacer(minLength: 0)
                            }
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .help(sessionOnly ? "New tab in this session's group (⌘T)" : "New tab (⌘T)")
                    }
                    .padding(8)
                }
            }
        }
        .frame(width: width)
        .background(.bar)
        .sheet(item: $manager, onDismiss: { Task { await client.refreshTabs() } }) { section in
            BrowserTabManager(section: section, send: client.tabLibrary, select: client.showLibraryResult)
        }
        .alert("Rename Tab Group", isPresented: Binding(get: { renamingGroup != nil }, set: { if !$0 { renamingGroup = nil } })) {
            TextField("Group name", text: $groupNameDraft)
            Button("Save") {
                if let g = renamingGroup { client.renameGroup(g.id, to: groupNameDraft) }
                renamingGroup = nil
            }
            Button("Cancel", role: .cancel) { renamingGroup = nil }
        }
        .alert("New Tab Group", isPresented: $showingNewGroupAlert) {
            TextField("Group name", text: $newGroupName)
            Button("Create") {
                _ = client.createGroup(name: newGroupName.isEmpty ? "Tab Group" : newGroupName, initialTab: creatingGroupForTab)
                creatingGroupForTab = nil
                newGroupName = ""
            }
            Button("Cancel", role: .cancel) {
                creatingGroupForTab = nil
                newGroupName = ""
            }
        }
    }

    @ViewBuilder private var managementButtons: some View {
        Button { manager = .tabs } label: {
            Image(systemName: "magnifyingglass").frame(width: 22, height: 28)
        }
        .buttonStyle(.plain).help("Search tabs and groups").accessibilityLabel("Search tabs")
        Button { manager = .cleanup } label: {
            Image(systemName: "sparkles").frame(width: 22, height: 28)
        }
        .buttonStyle(.plain).help("Clean Up Tabs").accessibilityLabel("Clean Up Tabs")
    }

    private var groupMenuButton: some View {
        Menu {
            if let sid = activeSessionID, activeSessionGroup == nil {
                Button {
                    let selected = client.selectedTabID.flatMap { tabsByID[$0] }
                    _ = client.createGroup(name: activeSessionTitle ?? "Session", sessionID: sid, initialTab: selected)
                } label: {
                    Label("Group for \"\(activeSessionTitle ?? "This Session")\"", systemImage: "link.badge.plus")
                }
            }
            Button {
                creatingGroupForTab = client.selectedTabID.flatMap { tabsByID[$0] }
                newGroupName = ""
                showingNewGroupAlert = true
            } label: {
                Label("New Tab Group…", systemImage: "rectangle.stack.badge.plus")
            }
            if !restorableGroups.isEmpty {
                Divider()
                Menu("Restore Saved Group") {
                    ForEach(restorableGroups) { g in
                        Button("\(displayName(for: g)) (\(g.savedTabs.count) tabs)") {
                            client.restoreGroup(g.id)
                        }
                    }
                }
            }
        } label: {
            Image(systemName: "rectangle.stack.badge.plus")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Tab groups")
    }

    private var scopeFilterToggle: some View {
        HStack(spacing: 1) {
            Button { sessionOnly = true } label: {
                Text("Session")
                    .font(.system(size: 11, weight: sessionOnly ? .semibold : .regular))
                    .foregroundStyle(sessionOnly ? .primary : .secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 3.5)
                    .background(sessionOnly ? Color.primary.opacity(0.14) : Color.clear, in: Capsule())
            }
            .buttonStyle(.plain)
            Button { sessionOnly = false } label: {
                Text("All (\(client.tabs.count))")
                    .font(.system(size: 11, weight: !sessionOnly ? .semibold : .regular))
                    .foregroundStyle(!sessionOnly ? .primary : .secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 3.5)
                    .background(!sessionOnly ? Color.primary.opacity(0.14) : Color.clear, in: Capsule())
            }
            .buttonStyle(.plain)
        }
        .padding(2)
        .background(Color.primary.opacity(0.06), in: Capsule())
        .help("Switch between this session's tab group and all open tabs")
    }

    @ViewBuilder
    private var sessionScopedTabs: some View {
        if let group = activeSessionGroup {
            if group.isRestorable {
                restorableGroupRow(group)
            } else {
                groupSection(group, allowCollapse: false)
            }
        } else {
            VStack(alignment: .leading, spacing: 6) {
                Text("No tabs linked to \(activeSessionTitle ?? "this session") yet.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 8)
        }
    }

    @ViewBuilder
    private var allGroupedTabs: some View {
        let groups = BrowserTabListLayout.ordered(client.groups, activeSessionID: activeSessionID)
        let loose = BrowserTabListLayout.looseTabIDs(client.tabs.map(\.id), groups: client.groups).compactMap { tabsByID[$0] }
        ForEach(groups) { group in
            groupSection(group, allowCollapse: true)
        }
        if groups.isEmpty {
            // No chat has tabs: the loose tabs are the whole list, so nothing folds them away.
            VStack(alignment: .leading, spacing: 2) {
                ForEach(loose) { tab in tabRow(tab, groupID: nil) }
            }
        }
        foldSection(otherTabs: groups.isEmpty ? [] : loose)
    }

    /// Tabs no chat uses and saved groups, in one row that stays closed until you open it (or
    /// it holds the tab that's showing).
    @ViewBuilder
    private func foldSection(otherTabs: [AgentBrowserClient.Tab]) -> some View {
        if let title = BrowserTabListLayout.foldTitle(otherTabs: otherTabs.count, savedGroups: restorableGroups.count) {
            let open = BrowserTabListLayout.isFoldOpen(otherTabIDs: otherTabs.map(\.id), selectedTabID: client.selectedTabID, choice: foldChoice)
            VStack(alignment: .leading, spacing: 2) {
                Button {
                    withAnimation(.easeOut(duration: 0.15)) { foldChoice = !open }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: open ? "chevron.down" : "chevron.right")
                            .font(.system(size: 8.5, weight: .bold))
                            .frame(width: 10)
                        Text(title)
                            .font(.system(size: 11, weight: .medium))
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Text("\(otherTabs.count + restorableGroups.count)")
                            .font(.system(size: 10, weight: .medium).monospacedDigit())
                    }
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 5)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(open ? "Hide \(title.lowercased())" : "Show \(title.lowercased())")
                .accessibilityIdentifier("browser-fold")

                if open {
                    ForEach(otherTabs) { tab in
                        tabRow(tab, groupID: nil).padding(.leading, 8)
                    }
                    ForEach(restorableGroups) { group in
                        restorableGroupRow(group).padding(.leading, 8)
                    }
                }
            }
            .padding(.top, 4)
        }
    }

    private func displayName(for group: Companion.BrowserTabGroup) -> String {
        if !group.name.isEmpty, group.name != "Session" { return group.name }
        if let sidStr = group.sessionID, let sid = UUID(uuidString: sidStr),
           let title = sessionTitleLookup?(sid)?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            return title
        }
        if let firstTab = group.tabIDs.compactMap({ tabsByID[$0] }).first,
           let host = URL(string: firstTab.url)?.host, !host.isEmpty {
            return host.replacingOccurrences(of: "^www\\.", with: "", options: .regularExpression)
        }
        if let firstSaved = group.savedTabs.first,
           let host = URL(string: firstSaved.url)?.host, !host.isEmpty {
            return host.replacingOccurrences(of: "^www\\.", with: "", options: .regularExpression)
        }
        return group.name.isEmpty ? "Tab Group" : group.name
    }

    /// A chat's tabs under its name (a chat bubble; a stack for a group you made yourself), with
    /// "This chat" on the one you're in.
    @ViewBuilder
    private func groupSection(_ group: Companion.BrowserTabGroup, allowCollapse: Bool) -> some View {
        let groupTabs = group.tabIDs.compactMap { tabsByID[$0] }
        let title = displayName(for: group)
        let isThisChat = BrowserTabListLayout.isActiveChat(group, activeSessionID: activeSessionID)
        let open = !allowCollapse || BrowserTabListLayout.isOpen(group, activeSessionID: activeSessionID,
                                                                 selectedTabID: client.selectedTabID, choice: openChoice[group.id])
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Button {
                    if allowCollapse {
                        withAnimation(.easeOut(duration: 0.15)) { openChoice[group.id] = !open }
                    }
                } label: {
                    HStack(spacing: 5) {
                        if allowCollapse {
                            Image(systemName: open ? "chevron.down" : "chevron.right")
                                .font(.system(size: 8.5, weight: .bold))
                                .foregroundStyle(.tertiary)
                                .frame(width: 10)
                        }
                        Image(systemName: group.sessionID != nil ? "bubble.left" : "square.stack")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.secondary)
                        Text(title)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        if isThisChat {
                            Text("This chat")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Color.primary.opacity(0.09), in: Capsule())
                                .fixedSize()
                        }
                        Spacer(minLength: 4)
                        Text("\(groupTabs.count)")
                            .font(.system(size: 10, weight: .medium).monospacedDigit())
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.leading, 7)
                    .padding(.trailing, 4)
                    .padding(.vertical, 5)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(allowCollapse ? (open ? "Hide \(title)'s tabs" : "Show \(title)'s tabs (\(groupTabs.count))") : title)
                .accessibilityIdentifier("browser-group-\(group.id)")
                .accessibilityValue(open ? "Open" : "Closed")

                Button {
                    client.newTab(inGroup: group.id)
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("New tab in \(title)")
            }
            .contextMenu { groupContextMenu(group) }

            if open {
                ForEach(groupTabs) { tab in
                    tabRow(tab, groupID: group.id)
                        .padding(.leading, 8)
                }
            }
        }
    }

    private func restorableGroupRow(_ group: Companion.BrowserTabGroup) -> some View {
        let title = displayName(for: group)
        return Button {
            client.restoreGroup(group.id)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "arrow.counterclockwise")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text("Restore \(group.savedTabs.count) saved tab\(group.savedTabs.count == 1 ? "" : "s")")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 5)
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
        .help("Restore \(group.savedTabs.count) saved tab\(group.savedTabs.count == 1 ? "" : "s") from \(title)")
        .contextMenu { groupContextMenu(group) }
    }

    private var compactHeader: some View {
        Group {
            if activeSessionID != nil {
                Button {
                    sessionOnly.toggle()
                } label: {
                    Image(systemName: sessionOnly ? "bubble.left.fill" : "square.grid.2x2")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(sessionOnly ? Color.accentColor : .secondary)
                        .frame(width: 30, height: 28)
                        .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
                .buttonStyle(.plain)
                .help(sessionOnly ? "Showing this session's tabs — click to show all (\(client.tabs.count))" : "Showing all \(client.tabs.count) tabs — click to filter to this session")
            } else {
                Image(systemName: "square.grid.2x2")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 30, height: 28)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 38)
    }

    @ViewBuilder
    private var compactSessionScopedTabs: some View {
        if let group = activeSessionGroup {
            if group.isRestorable {
                compactRestorableGroupTile(group)
            } else {
                let groupTabs = group.tabIDs.compactMap { tabsByID[$0] }
                ForEach(groupTabs) { tab in
                    compactTabTile(tab, groupID: group.id, groupTitle: displayName(for: group))
                }
            }
        } else {
            Image(systemName: "globe")
                .font(.system(size: 13))
                .foregroundStyle(.tertiary)
                .frame(width: 34, height: 34)
                .help("No tabs linked to \(activeSessionTitle ?? "this session") yet")
        }
    }

    @ViewBuilder
    private var compactAllGroupedTabs: some View {
        let groups = BrowserTabListLayout.ordered(client.groups, activeSessionID: activeSessionID)
        let loose = BrowserTabListLayout.looseTabIDs(client.tabs.map(\.id), groups: client.groups).compactMap { tabsByID[$0] }
        ForEach(Array(groups.enumerated()), id: \.element.id) { idx, group in
            let groupTabs = group.tabIDs.compactMap { tabsByID[$0] }
            let title = displayName(for: group)
            let isThisChat = BrowserTabListLayout.isActiveChat(group, activeSessionID: activeSessionID)
            let open = BrowserTabListLayout.isOpen(group, activeSessionID: activeSessionID,
                                                   selectedTabID: client.selectedTabID, choice: openChoice[group.id])
            if idx > 0 {
                Capsule()
                    .fill(Color.primary.opacity(0.10))
                    .frame(width: 24, height: 1)
                    .padding(.vertical, 2)
            }
            if open {
                ForEach(groupTabs) { tab in
                    compactTabTile(tab, groupID: group.id, groupTitle: title)
                }
            } else {
                compactCollapsedGroupTile(group, title: title, count: groupTabs.count, isThisChat: isThisChat)
            }
        }
        if groups.isEmpty {
            ForEach(loose) { tab in
                compactTabTile(tab, groupID: nil, groupTitle: nil)
            }
        } else if let foldTitle = BrowserTabListLayout.foldTitle(otherTabs: loose.count, savedGroups: restorableGroups.count) {
            let open = BrowserTabListLayout.isFoldOpen(otherTabIDs: loose.map(\.id), selectedTabID: client.selectedTabID, choice: foldChoice)
            Capsule()
                .fill(Color.primary.opacity(0.10))
                .frame(width: 24, height: 1)
                .padding(.vertical, 2)
            Button {
                withAnimation(.easeOut(duration: 0.15)) { foldChoice = !open }
            } label: {
                ZStack(alignment: .bottomTrailing) {
                    Image(systemName: open ? "chevron.down" : "ellipsis")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 34, height: 34)
                        .background(Color.primary.opacity(open ? 0.10 : 0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    compactCountBadge(loose.count + restorableGroups.count)
                }
                .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            .buttonStyle(.plain)
            .help(open ? "Hide \(foldTitle.lowercased())" : "\(foldTitle) (\(loose.count + restorableGroups.count))")
            .accessibilityIdentifier("browser-fold")
            if open {
                ForEach(loose) { tab in
                    compactTabTile(tab, groupID: nil, groupTitle: nil)
                }
                ForEach(restorableGroups) { group in
                    compactRestorableGroupTile(group)
                }
            }
        }
    }

    private func compactCollapsedGroupTile(_ group: Companion.BrowserTabGroup, title: String, count: Int, isThisChat: Bool) -> some View {
        Button {
            withAnimation(.easeOut(duration: 0.15)) { openChoice[group.id] = true }
        } label: {
            ZStack(alignment: .bottomTrailing) {
                Image(systemName: group.sessionID != nil ? "bubble.left" : "square.stack")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(isThisChat ? .primary : .secondary)
                    .frame(width: 34, height: 34)
                    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                compactCountBadge(count)
            }
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .help("\(title) (\(count) tab\(count == 1 ? "" : "s")) — click to expand")
        .accessibilityIdentifier("browser-group-\(group.id)")
        .accessibilityValue("Closed")
        .contextMenu { groupContextMenu(group) }
    }

    private func compactRestorableGroupTile(_ group: Companion.BrowserTabGroup) -> some View {
        let title = displayName(for: group)
        return Button {
            client.restoreGroup(group.id)
        } label: {
            ZStack(alignment: .bottomTrailing) {
                Image(systemName: "arrow.counterclockwise")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 34, height: 34)
                    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                compactCountBadge(group.savedTabs.count)
            }
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .help("Restore \(group.savedTabs.count) saved tab\(group.savedTabs.count == 1 ? "" : "s") from \(title)")
        .contextMenu { groupContextMenu(group) }
    }

    private func compactCountBadge(_ count: Int) -> some View {
        Text("\(count)")
            .font(.system(size: 8.5, weight: .bold).monospacedDigit())
            .foregroundStyle(.secondary)
            .padding(.horizontal, 3.5)
            .padding(.vertical, 0.5)
            .background(.regularMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))
            .offset(x: 2, y: 2)
    }

    private func compactTabTile(_ tab: AgentBrowserClient.Tab, groupID: String?, groupTitle: String?) -> some View {
        let active = tab.id == client.selectedTabID
        let host = URL(string: tab.url)?.host?.replacingOccurrences(of: "^www\\.", with: "", options: .regularExpression)
        let tooltip: String = {
            var parts = [tab.displayTitle]
            if let host, !host.isEmpty, host != tab.displayTitle { parts.append(host) }
            if let groupTitle, !groupTitle.isEmpty { parts.append(groupTitle) }
            return parts.joined(separator: " · ")
        }()
        return AgentBrowserCompactTabTile(
            tab: tab,
            active: active,
            tooltip: tooltip,
            onSelect: { client.selectTab(tab) }
        )
        .accessibilityIdentifier("browser-tab-\(tab.id)")
        .contextMenu { tabContextMenu(tab, groupID: groupID) }
    }

    private func tabRow(_ tab: AgentBrowserClient.Tab, groupID: String?) -> some View {
        let active = tab.id == client.selectedTabID
        let host = URL(string: tab.url)?.host?.replacingOccurrences(of: "^www\\.", with: "", options: .regularExpression)
        return AgentBrowserSidebarTabRow(
            tab: tab,
            title: tab.displayTitle,
            subtitle: host,
            active: active,
            onSelect: { client.selectTab(tab) },
            onClose: { client.closeTab(tab) }
        )
        .accessibilityIdentifier("browser-tab-\(tab.id)")
        .contextMenu { tabContextMenu(tab, groupID: groupID) }
    }

    @ViewBuilder
    private func tabContextMenu(_ tab: AgentBrowserClient.Tab, groupID: String?) -> some View {
        if let sid = activeSessionID {
            let alreadyInActiveSession = activeSessionGroup?.tabIDs.contains(tab.id) ?? false
            if !alreadyInActiveSession {
                Button {
                    client.assignTab(tab, toSession: sid, sessionTitle: activeSessionTitle ?? "Session")
                } label: {
                    Label("Add to \"\(activeSessionTitle ?? "This Session")\"", systemImage: "link")
                }
            }
        }
        Menu("Move to Group") {
            ForEach(client.groups) { g in
                if g.id != groupID {
                    Button(displayName(for: g)) { client.assignTab(tab, toGroup: g.id) }
                }
            }
            if !client.groups.isEmpty { Divider() }
            Button("New Group…") {
                creatingGroupForTab = tab
                newGroupName = ""
                showingNewGroupAlert = true
            }
        }
        if groupID != nil {
            Button("Remove from Group") {
                client.assignTab(tab, toGroup: nil)
            }
        }
        Divider()
        Button("Close Tab", role: .destructive) {
            client.closeTab(tab)
        }
    }

    @ViewBuilder
    private func groupContextMenu(_ group: Companion.BrowserTabGroup) -> some View {
        if group.isRestorable {
            Button {
                client.restoreGroup(group.id)
            } label: {
                Label("Restore \(group.savedTabs.count) Saved Tab\(group.savedTabs.count == 1 ? "" : "s")", systemImage: "arrow.counterclockwise")
            }
        } else {
            Button {
                client.newTab(inGroup: group.id)
            } label: {
                Label("New Tab in Group", systemImage: "plus")
            }
        }
        Button {
            renamingGroup = group
            groupNameDraft = group.name
        } label: {
            Label("Rename Group…", systemImage: "pencil")
        }
        if let sid = activeSessionID {
            let linkedHere = group.sessionID?.lowercased() == sid.uuidString.lowercased()
            if linkedHere {
                Button {
                    client.linkGroup(group.id, toSession: nil, sessionTitle: nil)
                } label: {
                    Label("Unlink from Session", systemImage: "link.badge.minus")
                }
            } else {
                Button {
                    client.linkGroup(group.id, toSession: sid, sessionTitle: activeSessionTitle)
                } label: {
                    Label("Link to \"\(activeSessionTitle ?? "This Session")\"", systemImage: "link")
                }
            }
        } else if group.sessionID != nil {
            Button {
                client.linkGroup(group.id, toSession: nil, sessionTitle: nil)
            } label: {
                Label("Unlink from Session", systemImage: "link.badge.minus")
            }
        }
        Divider()
        if !group.tabIDs.isEmpty {
            Button("Ungroup Tabs") {
                client.ungroup(group.id)
            }
        }
        Button(group.isRestorable ? "Remove Saved Group" : "Close Group", role: .destructive) {
            client.closeGroup(group.id)
        }
    }

    private func openContextAwareNewTab() {
        if sessionOnly, let sid = activeSessionID {
            if let existing = activeSessionGroup {
                client.newTab(inGroup: existing.id)
            } else {
                client.newTab(sessionID: sid, sessionTitle: activeSessionTitle ?? "Session")
            }
        } else if let sel = client.selectedTabID, let g = client.group(containing: sel) {
            client.newTab(inGroup: g.id)
        } else {
            client.newTab()
        }
    }
}

/// Lightweight cached favicon fetcher for Agent Browser tabs, falling back to a crisp
/// domain monogram when a site has no reachable icon.
@MainActor
final class BrowserFaviconCache {
    static let shared = BrowserFaviconCache()
    private var images: [String: NSImage] = [:]
    private var failed: Set<String> = []
    private var inflight: Set<String> = []

    func cached(for key: String) -> NSImage? { images[key] }

    func load(for key: String, candidates: [URL], completion: @escaping @MainActor (NSImage?) -> Void) {
        if let hit = images[key] { completion(hit); return }
        if failed.contains(key) || inflight.contains(key) || candidates.isEmpty { return }
        inflight.insert(key)
        Task {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 4
            config.timeoutIntervalForResource = 6
            let session = URLSession(configuration: config)
            var found: NSImage?
            for url in candidates {
                if let (data, response) = try? await session.data(from: url),
                   (response as? HTTPURLResponse)?.statusCode == 200,
                   let img = NSImage(data: data),
                   img.size.width > 0, img.size.height > 0 {
                    found = img
                    break
                }
            }
            session.invalidateAndCancel()
            inflight.remove(key)
            if let found {
                images[key] = found
            } else {
                failed.insert(key)
            }
            completion(found)
        }
    }
}

struct BrowserTabFavicon: View {
    let tab: AgentBrowserClient.Tab
    let size: CGFloat
    let active: Bool
    @State private var image: NSImage? = nil

    private var cacheKey: String {
        if let fav = tab.faviconUrl, !fav.isEmpty { return fav }
        if let host = URL(string: tab.url)?.host, !host.isEmpty { return host.lowercased() }
        return tab.url
    }

    private var candidateURLs: [URL] {
        var urls: [URL] = []
        if let fav = tab.faviconUrl, let u = URL(string: fav), ["http", "https"].contains(u.scheme?.lowercased() ?? "") {
            urls.append(u)
        }
        if let parsed = URL(string: tab.url),
           let scheme = parsed.scheme?.lowercased(), ["http", "https"].contains(scheme),
           let host = parsed.host, !host.isEmpty,
           let ico = URL(string: "\(scheme)://\(host)/favicon.ico") {
            if !urls.contains(ico) { urls.append(ico) }
        }
        return urls
    }

    private var monogram: String? {
        if let host = URL(string: tab.url)?.host?.replacingOccurrences(of: "^www\\.", with: "", options: .regularExpression),
           let first = host.first, first.isLetter || first.isNumber {
            return String(first).uppercased()
        }
        if let first = tab.displayTitle.first(where: { $0.isLetter || $0.isNumber }) {
            return String(first).uppercased()
        }
        return nil
    }

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: size, height: size)
                    .clipShape(RoundedRectangle(cornerRadius: 3.5, style: .continuous))
            } else if let monogram {
                Text(monogram)
                    .font(.system(size: max(10, size * 0.68), weight: .semibold, design: .rounded))
                    .foregroundStyle(active ? Color.white : .secondary)
                    .frame(width: size, height: size)
            } else {
                Image(systemName: "globe")
                    .font(.system(size: max(10, size * 0.72), weight: .medium))
                    .foregroundStyle(active ? Color.white : .secondary)
                    .frame(width: size, height: size)
            }
        }
        .task(id: cacheKey) {
            if let cached = BrowserFaviconCache.shared.cached(for: cacheKey) {
                image = cached
            } else {
                image = nil
                BrowserFaviconCache.shared.load(for: cacheKey, candidates: candidateURLs) { loaded in
                    image = loaded
                }
            }
        }
    }
}

struct AgentBrowserCompactTabTile: View {
    let tab: AgentBrowserClient.Tab
    let active: Bool
    let tooltip: String
    let onSelect: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: onSelect) {
            BrowserTabFavicon(tab: tab, size: 18, active: active)
                .frame(width: 34, height: 34)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(active ? Color.accentColor : hovered ? Color.primary.opacity(0.11) : Color.primary.opacity(0.05))
                )
                .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help(tooltip)
        .accessibilityLabel(tab.displayTitle)
        .accessibilityValue(active ? "Selected" : "")
    }
}

/// One tab: the one that's showing in solid accent blue with white text, so it can't be missed.
struct AgentBrowserSidebarTabRow: View {
    let tab: AgentBrowserClient.Tab
    let title: String
    let subtitle: String?
    let active: Bool
    let onSelect: () -> Void
    let onClose: () -> Void
    @State private var hovered = false

    var body: some View {
        HStack(spacing: 6) {
            BrowserTabFavicon(tab: tab, size: 15, active: active)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 11.5, weight: active ? .semibold : .regular))
                    .foregroundStyle(active ? AnyShapeStyle(Color.white) : AnyShapeStyle(.secondary))
                    .lineLimit(1)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 9.5))
                        .foregroundStyle(active ? AnyShapeStyle(Color.white.opacity(0.75)) : AnyShapeStyle(.tertiary))
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(active ? AnyShapeStyle(Color.white.opacity(0.85)) : AnyShapeStyle(.secondary))
                    .frame(width: 16, height: 16)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .opacity(hovered || active ? 1 : 0)
            .help("Close tab")
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(active ? Color.accentColor : hovered ? Color.primary.opacity(0.07) : Color.clear)
        )
        .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        .onTapGesture(perform: onSelect)
        .onHover { hovered = $0 }
    }
}

// MARK: - Interactive AppKit CDP Canvas
