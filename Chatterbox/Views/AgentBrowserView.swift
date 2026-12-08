import AppKit
import Carbon.HIToolbox
import SwiftUI

/// Embedded interactive viewer for Chatterbox's persistent headless `agent-browser` (Chrome CDP).
///
/// Opens on demand inside the center pane (with `FloatingChat` available in the bottom-right corner)
/// so you can watch agents browse, solve CAPTCHAs/SSO/2FA, or inspect pages without ever popping a
/// desktop Chrome window. Closing the view immediately stops screencasting and closes the WebSocket.
struct AgentBrowserView: View {
    @State private var client = AgentBrowserClient.shared
    @State private var urlDraft = ""
    @FocusState private var urlFocused: Bool
    @AppStorage("agentBrowserScopeOnly") private var sessionOnly = false
    @AppStorage("agentBrowserSidebarOpen") private var sidebarOpen = true
    @State private var renamingGroup: Companion.BrowserTabGroup?
    @State private var groupNameDraft = ""
    @State private var creatingGroupForTab: AgentBrowserClient.Tab?
    @State private var showingNewGroupAlert = false
    @State private var newGroupName = ""
    var activeSessionID: UUID? = nil
    var activeSessionTitle: String? = nil
    var sessionTitleLookup: ((UUID) -> String?)? = nil
    let onClose: () -> Void

    private var activeSessionGroup: Companion.BrowserTabGroup? {
        guard let sid = activeSessionID else { return nil }
        return client.group(forSession: sid)
    }

    private var tabsByID: [String: AgentBrowserClient.Tab] {
        Dictionary(uniqueKeysWithValues: client.tabs.map { ($0.id, $0) })
    }

    private var ungroupedTabs: [AgentBrowserClient.Tab] {
        let grouped = Set(client.groups.flatMap(\.tabIDs))
        return client.tabs.filter { !grouped.contains($0.id) }
    }

    private var liveGroups: [Companion.BrowserTabGroup] {
        client.groups.filter { !$0.tabIDs.isEmpty }
    }

    private var restorableGroups: [Companion.BrowserTabGroup] {
        client.groups.filter { $0.isRestorable }
    }

    var body: some View {
        HStack(spacing: 0) {
            if sidebarOpen {
                tabSidebar
                Divider()
            }
            VStack(spacing: 0) {
                navigationBar
                Divider()
                viewportArea
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear {
            client.sessionTitleLookup = sessionTitleLookup
            urlDraft = client.currentURL
            if let sid = activeSessionID {
                client.selectSessionTab(sid)
            }
            client.attach()
        }
        .onChange(of: activeSessionID) { _, next in
            client.sessionTitleLookup = sessionTitleLookup
            if let next {
                client.selectSessionTab(next)
            }
        }
        .onDisappear {
            client.detach()
        }
        .onChange(of: client.currentURL) { old, next in
            if !urlFocused || (old.isEmpty && urlDraft.isEmpty) { urlDraft = next }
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

    // MARK: - Vertical Tab Sidebar

    private var tabSidebar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                if activeSessionID != nil {
                    scopeFilterToggle
                } else {
                    Text("Tabs")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                }

                if client.isRunning {
                    groupMenuButton
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 38)

            Divider()

            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 8) {
                    if sessionOnly, let sid = activeSessionID {
                        sessionScopedTabs(sessionID: sid)
                    } else {
                        allGroupedTabs
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 8)
            }

            if client.isRunning {
                Divider()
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
        .frame(width: 232)
        .background(.bar)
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
    private func sessionScopedTabs(sessionID: UUID) -> some View {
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
        ForEach(liveGroups) { group in
            groupSection(group, allowCollapse: true)
        }
        if !ungroupedTabs.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                if !liveGroups.isEmpty {
                    Text("Ungrouped")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .textCase(.uppercase)
                        .padding(.horizontal, 8)
                        .padding(.top, 4)
                        .padding(.bottom, 2)
                }
                ForEach(ungroupedTabs) { tab in
                    tabRow(tab, groupColor: nil, groupID: nil)
                }
            }
        }
        if !restorableGroups.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text("Saved Groups")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .textCase(.uppercase)
                    .padding(.horizontal, 8)
                    .padding(.top, 4)
                ForEach(restorableGroups) { group in
                    restorableGroupRow(group)
                }
            }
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

    @ViewBuilder
    private func groupSection(_ group: Companion.BrowserTabGroup, allowCollapse: Bool) -> some View {
        let tint = Self.groupColor(group.color)
        let groupTabs = group.tabIDs.compactMap { tabsByID[$0] }
        let title = displayName(for: group)
        let isLinkedToActive = activeSessionID.map { group.sessionID?.lowercased() == $0.uuidString.lowercased() } ?? false
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Button {
                    if allowCollapse {
                        withAnimation(.easeOut(duration: 0.15)) {
                            client.toggleGroupCollapsed(group.id)
                        }
                    }
                } label: {
                    HStack(spacing: 5) {
                        if allowCollapse {
                            Image(systemName: group.collapsed ? "chevron.right" : "chevron.down")
                                .font(.system(size: 8.5, weight: .bold))
                                .foregroundStyle(tint)
                                .frame(width: 10)
                        }
                        Circle()
                            .fill(tint)
                            .frame(width: 7, height: 7)
                        Text(title)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(isLinkedToActive ? .primary : .secondary)
                            .lineLimit(1)
                        if group.sessionID != nil {
                            Image(systemName: "link")
                                .font(.system(size: 8.5, weight: .semibold))
                                .foregroundStyle(tint.opacity(0.9))
                        }
                        Spacer(minLength: 4)
                        Text("\(groupTabs.count)")
                            .font(.system(size: 9.5, weight: .bold).monospacedDigit())
                            .foregroundStyle(tint)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(tint.opacity(0.16), in: Capsule())
                    }
                    .padding(.leading, 7)
                    .padding(.trailing, 4)
                    .padding(.vertical, 5)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(allowCollapse ? (group.collapsed ? "Expand group (\(groupTabs.count) tabs)" : "Collapse group") : title)

                Button {
                    client.newTab(inGroup: group.id)
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(tint.opacity(0.9))
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("New tab in \(title)")
            }
            .background(tint.opacity(group.collapsed ? 0.12 : 0.16), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(tint.opacity(isLinkedToActive ? 0.50 : 0.25), lineWidth: 1)
            )
            .contextMenu { groupContextMenu(group) }

            if !allowCollapse || !group.collapsed {
                ForEach(groupTabs) { tab in
                    tabRow(tab, groupColor: tint, groupID: group.id)
                        .padding(.leading, 8)
                }
            }
        }
    }

    private func restorableGroupRow(_ group: Companion.BrowserTabGroup) -> some View {
        let tint = Self.groupColor(group.color)
        let title = displayName(for: group)
        return Button {
            client.restoreGroup(group.id)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "arrow.counterclockwise")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(tint)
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
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(tint.opacity(0.08), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(tint.opacity(0.35), style: StrokeStyle(lineWidth: 1, dash: [3, 2]))
            )
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
        .help("Restore \(group.savedTabs.count) saved tab\(group.savedTabs.count == 1 ? "" : "s") from \(title)")
        .contextMenu { groupContextMenu(group) }
    }

    private func tabRow(_ tab: AgentBrowserClient.Tab, groupColor: Color?, groupID: String?) -> some View {
        let active = tab.id == client.selectedTabID
        let host = URL(string: tab.url)?.host?.replacingOccurrences(of: "^www\\.", with: "", options: .regularExpression)
        return AgentBrowserSidebarTabRow(
            title: tab.displayTitle,
            subtitle: host,
            active: active,
            accent: groupColor,
            onSelect: { client.selectTab(tab) },
            onClose: { client.closeTab(tab) }
        )
        .contextMenu {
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
        Menu("Color") {
            ForEach(Companion.BrowserTabGroup.palette, id: \.self) { name in
                Button {
                    client.setGroupColor(name, forGroup: group.id)
                } label: {
                    if group.color == name {
                        Label(name.capitalized, systemImage: "checkmark")
                    } else {
                        Text(name.capitalized)
                    }
                }
            }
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

    static func groupColor(_ name: String) -> Color {
        switch name.lowercased() {
        case "purple": return .purple
        case "teal": return .teal
        case "orange": return .orange
        case "pink": return .pink
        case "green": return .green
        case "amber", "yellow": return .yellow
        case "indigo": return .indigo
        default: return .blue
        }
    }

    private var statusPill: some View {
        let running = client.isRunning
        let visible = client.browserMode == "visible"
        return HStack(spacing: 5) {
            Circle()
                .fill(running ? (visible ? Color.orange : Color.green) : Color.secondary.opacity(0.45))
                .frame(width: 6, height: 6)
            Text(client.busyAction ?? (running ? (visible ? "Chrome Window" : "Headless") : "Stopped"))
                .font(.caption2.weight(.medium))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(Color.primary.opacity(0.06), in: Capsule())
    }

    // MARK: - Navigation Bar

    private var navigationBar: some View {
        HStack(spacing: 6) {
            Button {
                withAnimation(.easeOut(duration: 0.16)) { sidebarOpen.toggle() }
            } label: {
                Image(systemName: "sidebar.left")
                    .foregroundStyle(sidebarOpen ? Color.accentColor : .secondary)
            }
            .help(sidebarOpen ? "Hide tab sidebar" : "Show tab sidebar")

            Button { client.goBack() } label: { Image(systemName: "chevron.left") }
                .disabled(!client.canGoBack || client.state != .connected)
                .help("Back")
            Button { client.goForward() } label: { Image(systemName: "chevron.right") }
                .disabled(!client.canGoForward || client.state != .connected)
                .help("Forward")
            Button { client.reload() } label: { Image(systemName: "arrow.clockwise") }
                .disabled(client.state != .connected)
                .help("Reload (⌘R)")

            HStack(spacing: 6) {
                Image(systemName: client.currentURL.hasPrefix("https://") ? "lock.fill" : "globe")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                TextField("Enter URL or search…", text: $urlDraft)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .focused($urlFocused)
                    .onSubmit {
                        urlFocused = false
                        client.navigate(to: urlDraft)
                    }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(urlFocused ? Color.accentColor.opacity(0.7) : Color.primary.opacity(0.1), lineWidth: 1)
            )
            .disabled(!client.isRunning)

            Menu {
                if client.savedSites.isEmpty {
                    Text("No saved sites yet")
                } else {
                    ForEach(client.savedSites) { site in
                        Button(site.name) { client.openSavedSite(site) }
                    }
                    Divider()
                    Menu("Open in New Tab") {
                        ForEach(client.savedSites) { site in
                            Button(site.name) { client.openSavedSite(site, newTab: true) }
                        }
                    }
                }
            } label: {
                Image(systemName: "bookmark")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .disabled(!client.isRunning)
            .help("Saved Sites (sites.json)")

            Button { client.fitWindow.toggle() } label: {
                Image(systemName: client.fitWindow ? "rectangle.arrowtriangle.2.inward" : "aspectratio")
                    .foregroundStyle(client.fitWindow ? Color.accentColor : .primary)
            }
            .disabled(!client.isRunning)
            .help(client.fitWindow
                  ? "Fit-Window active — click to restore 1440×960 default viewport"
                  : "Viewport locked to 1440×960 so agent layouts stay steady — click to fit window")

            Button { client.revealDownloads() } label: {
                Image(systemName: "arrow.down.circle")
            }
            .help("Show Agent Browser Downloads in Finder")

            if client.browserMode == "visible" {
                Button { client.switchBackToHeadless() } label: {
                    Image(systemName: "eye.slash")
                }
                .disabled(client.busyAction != nil)
                .help("Switch persistent Chrome back to headless mode")
            } else {
                Button { client.popOutVisible() } label: {
                    Image(systemName: "macwindow.badge.plus")
                }
                .disabled(client.busyAction != nil)
                .help("Pop out visible Chrome window (escape hatch for Touch ID passkeys)")
            }

            statusPill

            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Close Browser (⌥⌘B)")
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 10)
        .frame(height: 38)
        .background(.bar)
    }

    // MARK: - Viewport

    @ViewBuilder
    private var viewportArea: some View {
        ZStack {
            Color(nsColor: NSColor(white: 0.08, alpha: 1))

            switch client.state {
            case .stopped:
                ContentUnavailableView {
                    Label("Agent Browser is Stopped", systemImage: "globe")
                } description: {
                    Text("Start the isolated headless Chrome session shared by your agents. Your personal Chrome and logins are never touched.")
                } actions: {
                    Button("Start Browser") { client.startBrowser() }
                        .buttonStyle(.borderedProminent)
                        .disabled(client.busyAction != nil)
                }

            case .starting:
                VStack(spacing: 12) {
                    ProgressView()
                    Text(client.busyAction ?? "Starting headless Chrome…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }

            case .error(let message):
                ContentUnavailableView {
                    Label("Couldn't Connect to Agent Browser", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(message)
                } actions: {
                    HStack(spacing: 10) {
                        Button("Retry") { Task { await client.refreshTabs(autoConnect: true) } }
                            .buttonStyle(.bordered)
                        Button("Start Browser") { client.startBrowser() }
                            .buttonStyle(.borderedProminent)
                    }
                }

            case .connecting, .connected:
                if client.tabs.isEmpty && client.state == .connected {
                    ContentUnavailableView {
                        Label("No Open Tabs", systemImage: "rectangle.stack")
                    } actions: {
                        Button("New Tab") { client.newTab() }
                            .buttonStyle(.borderedProminent)
                    }
                } else {
                    AgentBrowserCanvasView(
                        client: client,
                        frame: client.currentFrame,
                        viewportSize: CGSize(width: client.viewportWidth, height: client.viewportHeight),
                        onFocusAddressBar: { urlFocused = true }
                    )
                    .clipped()
                    if client.currentFrame == nil {
                        VStack(spacing: 10) {
                            ProgressView()
                            Text("Connecting to Chrome…")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(16)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10))
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
    }
}

private struct AgentBrowserSidebarTabRow: View {
    let title: String
    let subtitle: String?
    let active: Bool
    var accent: Color? = nil
    let onSelect: () -> Void
    let onClose: () -> Void
    @State private var hovered = false

    var body: some View {
        HStack(spacing: 6) {
            if let accent {
                Capsule()
                    .fill(accent.opacity(active ? 0.95 : 0.45))
                    .frame(width: 2.5, height: 22)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 11.5, weight: active ? .semibold : .regular))
                    .foregroundStyle(active ? .primary : .secondary)
                    .lineLimit(1)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 9.5))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(.secondary)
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
                .fill(
                    active
                        ? (accent?.opacity(0.20) ?? Color.primary.opacity(0.14))
                        : hovered ? Color.primary.opacity(0.07) : Color.clear
                )
        )
        .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        .onTapGesture(perform: onSelect)
        .onHover { hovered = $0 }
    }
}

// MARK: - Interactive AppKit CDP Canvas

private struct AgentBrowserCanvasView: NSViewRepresentable {
    let client: AgentBrowserClient
    let frame: NSImage?
    let viewportSize: CGSize
    let onFocusAddressBar: () -> Void

    func makeNSView(context: Context) -> AgentBrowserNSView {
        let view = AgentBrowserNSView()
        view.client = client
        view.onFocusAddressBar = onFocusAddressBar
        return view
    }

    func updateNSView(_ nsView: AgentBrowserNSView, context: Context) {
        nsView.client = client
        nsView.onFocusAddressBar = onFocusAddressBar
        nsView.viewportSize = viewportSize
        if nsView.frameImage !== frame {
            nsView.frameImage = frame
            nsView.needsDisplay = true
        }
    }
}

private final class AgentBrowserNSView: NSView {
    weak var client: AgentBrowserClient?
    var onFocusAddressBar: (() -> Void)?
    var frameImage: NSImage?
    var viewportSize: CGSize = CGSize(width: 1440, height: 960)
    private var tracking: NSTrackingArea?
    private var pressedButtonsMask = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        clipsToBounds = true
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        wantsLayer = true
        clipsToBounds = true
    }

    override var acceptsFirstResponder: Bool { true }
    override var isOpaque: Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        tracking = area
    }

    override func layout() {
        super.layout()
        let size = bounds.size
        Task { @MainActor [weak client] in
            client?.updateFitContainerSize(size)
        }
    }

    private func renderedRect() -> NSRect {
        let imgSize = frameImage?.size ?? viewportSize
        guard imgSize.width > 0, imgSize.height > 0, bounds.width > 0, bounds.height > 0 else { return bounds }
        let scale = min(bounds.width / imgSize.width, bounds.height / imgSize.height)
        let w = imgSize.width * scale
        let h = imgSize.height * scale
        return NSRect(x: (bounds.width - w) / 2, y: (bounds.height - h) / 2, width: w, height: h)
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor(white: 0.08, alpha: 1).setFill()
        bounds.fill()
        guard let image = frameImage else { return }
        let dest = renderedRect()
        NSGraphicsContext.current?.imageInterpolation = .high
        image.draw(in: dest, from: .zero, operation: .sourceOver, fraction: 1)
    }

    private func cdpPoint(for event: NSEvent) -> (Double, Double)? {
        let local = convert(event.locationInWindow, from: nil)
        let dest = renderedRect()
        guard dest.width > 0, dest.height > 0 else { return nil }
        let nx = (local.x - dest.minX) / dest.width
        // AppKit Y is bottom-up; CDP Y is top-down.
        let ny = 1.0 - ((local.y - dest.minY) / dest.height)
        guard nx >= 0, nx <= 1, ny >= 0, ny <= 1 else { return nil }
        let x = Double(nx * viewportSize.width)
        let y = Double(ny * viewportSize.height)
        return (x, y)
    }

    private func cdpModifiers(_ flags: NSEvent.ModifierFlags) -> Int {
        var m = 0
        if flags.contains(.option) { m |= 1 }
        if flags.contains(.control) { m |= 2 }
        if flags.contains(.command) { m |= 4 }
        if flags.contains(.shift) { m |= 8 }
        return m
    }

    // MARK: Mouse & Scroll

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        pressedButtonsMask |= 1
        guard let (x, y) = cdpPoint(for: event) else { return }
        client?.dispatchMouse(type: "mousePressed", x: x, y: y, button: "left", buttons: pressedButtonsMask, clickCount: max(1, event.clickCount), modifiers: cdpModifiers(event.modifierFlags))
    }

    override func mouseUp(with event: NSEvent) {
        pressedButtonsMask &= ~1
        guard let (x, y) = cdpPoint(for: event) else { return }
        client?.dispatchMouse(type: "mouseReleased", x: x, y: y, button: "left", buttons: pressedButtonsMask, clickCount: max(1, event.clickCount), modifiers: cdpModifiers(event.modifierFlags))
    }

    override func mouseDragged(with event: NSEvent) {
        guard let (x, y) = cdpPoint(for: event) else { return }
        client?.dispatchMouse(type: "mouseMoved", x: x, y: y, button: "left", buttons: pressedButtonsMask, modifiers: cdpModifiers(event.modifierFlags))
    }

    override func rightMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        pressedButtonsMask |= 2
        guard let (x, y) = cdpPoint(for: event) else { return }
        client?.dispatchMouse(type: "mousePressed", x: x, y: y, button: "right", buttons: pressedButtonsMask, clickCount: max(1, event.clickCount), modifiers: cdpModifiers(event.modifierFlags))
    }

    override func rightMouseUp(with event: NSEvent) {
        pressedButtonsMask &= ~2
        guard let (x, y) = cdpPoint(for: event) else { return }
        client?.dispatchMouse(type: "mouseReleased", x: x, y: y, button: "right", buttons: pressedButtonsMask, clickCount: max(1, event.clickCount), modifiers: cdpModifiers(event.modifierFlags))
    }

    override func rightMouseDragged(with event: NSEvent) {
        guard let (x, y) = cdpPoint(for: event) else { return }
        client?.dispatchMouse(type: "mouseMoved", x: x, y: y, button: "right", buttons: pressedButtonsMask, modifiers: cdpModifiers(event.modifierFlags))
    }

    override func otherMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        pressedButtonsMask |= 4
        guard let (x, y) = cdpPoint(for: event) else { return }
        client?.dispatchMouse(type: "mousePressed", x: x, y: y, button: "middle", buttons: pressedButtonsMask, clickCount: max(1, event.clickCount), modifiers: cdpModifiers(event.modifierFlags))
    }

    override func otherMouseUp(with event: NSEvent) {
        pressedButtonsMask &= ~4
        guard let (x, y) = cdpPoint(for: event) else { return }
        client?.dispatchMouse(type: "mouseReleased", x: x, y: y, button: "middle", buttons: pressedButtonsMask, clickCount: max(1, event.clickCount), modifiers: cdpModifiers(event.modifierFlags))
    }

    override func mouseMoved(with event: NSEvent) {
        guard let (x, y) = cdpPoint(for: event) else { return }
        client?.dispatchMouse(type: "mouseMoved", x: x, y: y, button: "none", buttons: pressedButtonsMask, modifiers: cdpModifiers(event.modifierFlags))
    }

    override func scrollWheel(with event: NSEvent) {
        guard let (x, y) = cdpPoint(for: event) else { return }
        let scale: Double = event.hasPreciseScrollingDeltas ? 1.0 : 28.0
        let dx = -Double(event.scrollingDeltaX) * scale
        let dy = -Double(event.scrollingDeltaY) * scale
        guard dx != 0 || dy != 0 else { return }
        client?.dispatchWheel(x: x, y: y, deltaX: dx, deltaY: dy, modifiers: cdpModifiers(event.modifierFlags))
    }

    // MARK: Keyboard & Shortcuts

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self else { return super.performKeyEquivalent(with: event) }
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if mods == .command {
            switch key {
            case "v":
                if let text = NSPasteboard.general.string(forType: .string) {
                    client?.insertText(text)
                }
                return true
            case "c":
                client?.copySelectionToPasteboard()
                return true
            case "x":
                client?.copySelectionToPasteboard()
                client?.dispatchKey(type: "rawKeyDown", key: "Backspace", code: "Backspace", windowsVirtualKeyCode: 8)
                client?.dispatchKey(type: "keyUp", key: "Backspace", code: "Backspace", windowsVirtualKeyCode: 8)
                return true
            case "a":
                client?.selectAllInPage()
                return true
            case "z":
                client?.undoInPage(redo: false)
                return true
            case "r":
                client?.reload()
                return true
            case "l":
                onFocusAddressBar?()
                return true
            case "t":
                client?.newTab()
                return true
            case "w":
                if let id = client?.selectedTabID, let tab = client?.tabs.first(where: { $0.id == id }) {
                    client?.closeTab(tab)
                }
                return true
            default:
                break
            }
        } else if mods == [.command, .shift], key == "z" {
            client?.undoInPage(redo: true)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        let mods = cdpModifiers(event.modifierFlags)
        let mapped = mapKey(event)
        if let text = mapped.text, !text.isEmpty, mods & (2 | 4) == 0 {
            if mapped.isPrintableASCII {
                client?.dispatchKey(type: "keyDown", key: mapped.key, code: mapped.code, windowsVirtualKeyCode: mapped.vk, text: text, modifiers: mods)
            } else {
                client?.insertText(text)
            }
        } else {
            client?.dispatchKey(type: "rawKeyDown", key: mapped.key, code: mapped.code, windowsVirtualKeyCode: mapped.vk, text: mapped.key == "Enter" ? "\r" : nil, modifiers: mods)
            if mapped.key == "Enter", mods == 0 {
                client?.dispatchKey(type: "char", key: "Enter", code: mapped.code, windowsVirtualKeyCode: 13, text: "\r", modifiers: 0)
            }
        }
    }

    override func keyUp(with event: NSEvent) {
        let mods = cdpModifiers(event.modifierFlags)
        let mapped = mapKey(event)
        client?.dispatchKey(type: "keyUp", key: mapped.key, code: mapped.code, windowsVirtualKeyCode: mapped.vk, modifiers: mods)
    }

    private struct MappedKey {
        let key: String
        let code: String
        let vk: Int
        let text: String?
        let isPrintableASCII: Bool
    }

    private func mapKey(_ event: NSEvent) -> MappedKey {
        switch Int(event.keyCode) {
        case kVK_Return, kVK_ANSI_KeypadEnter: return MappedKey(key: "Enter", code: "Enter", vk: 13, text: nil, isPrintableASCII: false)
        case kVK_Tab: return MappedKey(key: "Tab", code: "Tab", vk: 9, text: nil, isPrintableASCII: false)
        case kVK_Delete: return MappedKey(key: "Backspace", code: "Backspace", vk: 8, text: nil, isPrintableASCII: false)
        case kVK_ForwardDelete: return MappedKey(key: "Delete", code: "Delete", vk: 46, text: nil, isPrintableASCII: false)
        case kVK_Escape: return MappedKey(key: "Escape", code: "Escape", vk: 27, text: nil, isPrintableASCII: false)
        case kVK_LeftArrow: return MappedKey(key: "ArrowLeft", code: "ArrowLeft", vk: 37, text: nil, isPrintableASCII: false)
        case kVK_RightArrow: return MappedKey(key: "ArrowRight", code: "ArrowRight", vk: 39, text: nil, isPrintableASCII: false)
        case kVK_UpArrow: return MappedKey(key: "ArrowUp", code: "ArrowUp", vk: 38, text: nil, isPrintableASCII: false)
        case kVK_DownArrow: return MappedKey(key: "ArrowDown", code: "ArrowDown", vk: 40, text: nil, isPrintableASCII: false)
        case kVK_Home: return MappedKey(key: "Home", code: "Home", vk: 36, text: nil, isPrintableASCII: false)
        case kVK_End: return MappedKey(key: "End", code: "End", vk: 35, text: nil, isPrintableASCII: false)
        case kVK_PageUp: return MappedKey(key: "PageUp", code: "PageUp", vk: 33, text: nil, isPrintableASCII: false)
        case kVK_PageDown: return MappedKey(key: "PageDown", code: "PageDown", vk: 34, text: nil, isPrintableASCII: false)
        case kVK_Space: return MappedKey(key: " ", code: "Space", vk: 32, text: " ", isPrintableASCII: true)
        default:
            let chars = event.characters ?? ""
            let base = event.charactersIgnoringModifiers ?? chars
            let scalar = chars.unicodeScalars.first
            let isPrintable = scalar.map { $0.value >= 32 && $0.value != 127 } ?? false
            let isASCII = scalar.map { $0.value >= 32 && $0.value < 127 } ?? false
            let vk: Int = {
                if let u = base.uppercased().unicodeScalars.first {
                    if u.value >= 65 && u.value <= 90 { return Int(u.value) }
                    if u.value >= 48 && u.value <= 57 { return Int(u.value) }
                }
                return 0
            }()
            let code: String = {
                if let u = base.uppercased().unicodeScalars.first {
                    if u.value >= 65 && u.value <= 90 { return "Key\(Character(u))" }
                    if u.value >= 48 && u.value <= 57 { return "Digit\(Character(u))" }
                }
                return ""
            }()
            return MappedKey(key: chars.isEmpty ? "Unidentified" : chars, code: code, vk: vk, text: isPrintable ? chars : nil, isPrintableASCII: isASCII)
        }
    }
}

// MARK: - Picture-in-Picture Preview

/// Floating Picture-in-Picture preview of the session's persistent Agent Browser tab.
///
/// Streams live CDP frames over the top-right corner of the chat without disturbing the browser's
/// 1440×960 layout viewport. Hovering reveals a centered "Open to Full Screen" button and a close
/// control; dragging lets the user reposition it out of the way of transcript content.
struct AgentBrowserPiPView: View {
    let sessionID: UUID
    var sessionTitleLookup: ((UUID) -> String?)? = nil
    var width: CGFloat = 384
    let onExpand: () -> Void
    let onClose: () -> Void

    @State private var client = AgentBrowserClient.shared
    @State private var isHovered = false
    @State private var dragOffset: CGSize = .zero
    @GestureState private var activeDrag: CGSize = .zero

    private var height: CGFloat { (width * 2 / 3).rounded() }

    private var displayCaption: String {
        let title = client.currentTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !title.isEmpty { return title }
        if let host = URL(string: client.currentURL)?.host, !host.isEmpty { return host }
        return client.currentURL
    }

    var body: some View {
        ZStack {
            Color(white: 0.08)

            switch client.state {
            case .stopped:
                VStack(spacing: 8) {
                    Image(systemName: "globe")
                        .font(.system(size: 22))
                        .foregroundStyle(.secondary)
                    Text("Agent Browser is stopped")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    Button("Start Browser") { client.startBrowser() }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                }
                .padding(12)

            case .starting:
                VStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(client.busyAction ?? "Starting Chrome…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

            case .error(let message):
                VStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 18))
                        .foregroundStyle(.secondary)
                    Text(message)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                    Button("Retry") { Task { await client.refreshTabs(autoConnect: true) } }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
                .padding(12)

            case .connecting, .connected:
                if let frame = client.currentFrame {
                    Image(nsImage: frame)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fit)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if client.tabs.isEmpty && client.state == .connected {
                    VStack(spacing: 6) {
                        Image(systemName: "rectangle.stack")
                            .font(.system(size: 20))
                            .foregroundStyle(.secondary)
                        Text("No open tabs")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    VStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Connecting to Chrome…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if isHovered {
                Color.black.opacity(0.38)
                    .allowsHitTesting(false)
                    .transition(.opacity)

                Button(action: onExpand) {
                    Label("Open to Full Screen", systemImage: "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(Capsule().fill(Color.black.opacity(0.68)))
                        .overlay(Capsule().strokeBorder(Color.white.opacity(0.26), lineWidth: 1))
                        .shadow(color: .black.opacity(0.4), radius: 10, y: 2)
                }
                .buttonStyle(.plain)
                .help("Open Agent Browser in full screen")
                .accessibilityLabel("Open to Full Screen")
                .accessibilityIdentifier("browser-pip-expand")
                .transition(.scale(scale: 0.96).combined(with: .opacity))

                VStack {
                    HStack {
                        Spacer()
                        Button(action: onClose) {
                            Image(systemName: "xmark")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(.white.opacity(0.92))
                                .frame(width: 24, height: 24)
                                .background(Circle().fill(Color.black.opacity(0.62)))
                                .overlay(Circle().strokeBorder(Color.white.opacity(0.22), lineWidth: 0.75))
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .help("Close preview")
                        .accessibilityLabel("Close Agent Browser preview")
                        .accessibilityIdentifier("browser-pip-close")
                    }
                    Spacer()
                    if !displayCaption.isEmpty {
                        HStack {
                            Text(displayCaption)
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.white.opacity(0.9))
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(Capsule().fill(Color.black.opacity(0.60)))
                                .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 0.5))
                            Spacer(minLength: 0)
                        }
                    }
                }
                .padding(8)
                .transition(.opacity)
            }
        }
        .frame(width: width, height: height)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.white.opacity(isHovered ? 0.24 : 0.14), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.45), radius: 20, y: 8)
        .offset(x: dragOffset.width + activeDrag.width, y: dragOffset.height + activeDrag.height)
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.15)) { isHovered = hovering }
        }
        .gesture(
            DragGesture(minimumDistance: 8)
                .updating($activeDrag) { value, state, _ in
                    state = value.translation
                }
                .onEnded { value in
                    dragOffset.width += value.translation.width
                    dragOffset.height += value.translation.height
                }
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("agent-browser-pip")
        .onAppear {
            if let sessionTitleLookup { client.sessionTitleLookup = sessionTitleLookup }
            client.selectSessionTab(sessionID)
            client.attach()
        }
        .onChange(of: sessionID) { _, next in
            if let sessionTitleLookup { client.sessionTitleLookup = sessionTitleLookup }
            client.selectSessionTab(next)
        }
        .onDisappear {
            client.detach()
        }
    }
}
