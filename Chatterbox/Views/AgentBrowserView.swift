import AppKit
import Carbon.HIToolbox
import SwiftUI

/// Embedded interactive viewer for Chatterbox's persistent headless `agent-browser` (Chrome CDP).
///
/// Opens on demand inside the center pane (with `FloatingChat` available in the bottom-right corner)
/// so you can watch agents browse, solve CAPTCHAs/SSO/2FA, or inspect pages without ever popping a
/// desktop Chrome window. Closing the view immediately stops screencasting and closes the WebSocket.
struct AgentBrowserView: View {
    enum SidebarMode: String, CaseIterable {
        case full
        case icons
        case hidden

        var next: SidebarMode {
            switch self {
            case .full: return .icons
            case .icons: return .hidden
            case .hidden: return .full
            }
        }

        var iconName: String {
            switch self {
            case .full: return "sidebar.left"
            case .icons: return "sidebar.squares.left"
            case .hidden: return "sidebar.left"
            }
        }

        var helpText: String {
            switch self {
            case .full: return "Switch tab sidebar to icons only (or drag divider; right-click for options)"
            case .icons: return "Hide tab sidebar (or drag divider; right-click for options)"
            case .hidden: return "Show tab sidebar (right-click for options)"
            }
        }
    }

    @State private var client = AgentBrowserClient.shared
    @State private var urlDraft = ""
    @State private var statusPillHovered = false
    @FocusState private var urlFocused: Bool
    @AppStorage("agentBrowserSidebarOpen") private var legacySidebarOpen = true
    @AppStorage("agentBrowserSidebarMode") private var sidebarModeRaw = ""
    @AppStorage("agentBrowserSidebarWidth") private var storedSidebarWidth = 232.0
    @State private var dragStartWidth: CGFloat? = nil
    @State private var dragPreviewWidth: CGFloat? = nil
    @State private var dividerHovered = false
    var activeSessionID: UUID? = nil
    var activeSessionTitle: String? = nil
    var sessionTitleLookup: ((UUID) -> String?)? = nil
    var defaultProjectFolder: String? = nil
    var defaultStudioID: UUID? = nil
    var availableProjects: [(name: String, folder: String)] = []
    var availableStudios: [(name: String, id: UUID)] = []
    var compact: Bool = false
    var width: CGFloat = 232
    let onClose: () -> Void

    private static let minFullWidth: CGFloat = 160
    private static let maxFullWidth: CGFloat = 340
    private static let iconsWidth: CGFloat = 52
    private static let collapseToIconsThreshold: CGFloat = 120
    private static let hideThreshold: CGFloat = 30

    private var sidebarMode: SidebarMode {
        if let mode = SidebarMode(rawValue: sidebarModeRaw) { return mode }
        return legacySidebarOpen ? .full : .hidden
    }

    private func setSidebarMode(_ mode: SidebarMode) {
        sidebarModeRaw = mode.rawValue
        legacySidebarOpen = (mode != .hidden)
    }

    private var effectiveFullWidth: CGFloat {
        min(Self.maxFullWidth, max(Self.minFullWidth, CGFloat(storedSidebarWidth)))
    }

    private var displayedSidebarMode: SidebarMode {
        guard let preview = dragPreviewWidth else { return sidebarMode }
        if preview <= Self.hideThreshold { return .hidden }
        if preview < Self.collapseToIconsThreshold { return .icons }
        return .full
    }

    private var displayedSidebarWidth: CGFloat {
        switch displayedSidebarMode {
        case .hidden: return 0
        case .icons: return Self.iconsWidth
        case .full:
            if let preview = dragPreviewWidth {
                return min(Self.maxFullWidth, max(Self.minFullWidth, preview))
            }
            return effectiveFullWidth
        }
    }

    var body: some View {
        let mode = displayedSidebarMode
        HStack(spacing: 0) {
            if mode != .hidden {
                AgentBrowserTabSidebar(
                    activeSessionID: activeSessionID,
                    activeSessionTitle: activeSessionTitle,
                    sessionTitleLookup: sessionTitleLookup,
                    compact: mode == .icons,
                    width: displayedSidebarWidth
                )
                sidebarResizeDivider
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
    }

    private var statusPill: some View {
        let running = client.isRunning
        let visible = client.browserMode == "visible"
        return Button {
            if !running {
                client.startBrowser()
            } else if visible {
                client.switchBackToHeadless()
            } else {
                client.popOutVisible()
            }
        } label: {
            HStack(spacing: 5) {
                Circle()
                    .fill(running ? (visible ? Color.orange : Color.green) : Color.secondary.opacity(0.45))
                    .frame(width: 6, height: 6)
                Text(client.busyAction ?? (running ? (visible ? "Chrome Window" : "Headless") : "Stopped"))
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(statusPillHovered ? .primary : .secondary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Color.primary.opacity(statusPillHovered ? 0.12 : 0.06), in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(client.busyAction != nil)
        .onHover { hovering in
            statusPillHovered = hovering
        }
        .help(running
              ? (visible ? "Click to switch back to headless mode" : "Click to open a visible Chrome window")
              : "Click to start headless Chrome")
    }

    private var sidebarResizeDivider: some View {
        ZStack {
            Rectangle()
                .fill(dragStartWidth != nil ? Color.accentColor.opacity(0.65) : (dividerHovered ? Color.primary.opacity(0.22) : Color(nsColor: .separatorColor)))
                .frame(width: dragStartWidth != nil ? 2 : 1)
        }
        .frame(width: 6)
        .contentShape(Rectangle())
        .onHover { hovering in
            if hovering && !dividerHovered {
                NSCursor.resizeLeftRight.push()
            } else if !hovering && dividerHovered {
                NSCursor.pop()
            }
            dividerHovered = hovering
        }
        .onDisappear {
            if dividerHovered {
                NSCursor.pop()
                dividerHovered = false
            }
        }
        .onTapGesture(count: 2) {
            withAnimation(.easeOut(duration: 0.16)) {
                setSidebarMode(sidebarMode == .icons ? .full : .icons)
            }
        }
        .gesture(
            DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { value in
                    if dragStartWidth == nil {
                        dragStartWidth = (sidebarMode == .icons) ? Self.iconsWidth : effectiveFullWidth
                    }
                    let proposed = (dragStartWidth ?? effectiveFullWidth) + value.translation.width
                    dragPreviewWidth = proposed
                }
                .onEnded { value in
                    let start = dragStartWidth ?? ((sidebarMode == .icons) ? Self.iconsWidth : effectiveFullWidth)
                    let finalWidth = start + value.translation.width
                    dragStartWidth = nil
                    dragPreviewWidth = nil
                    withAnimation(.easeOut(duration: 0.16)) {
                        if finalWidth <= Self.hideThreshold {
                            setSidebarMode(.hidden)
                        } else if finalWidth < Self.collapseToIconsThreshold {
                            setSidebarMode(.icons)
                        } else {
                            storedSidebarWidth = Double(min(Self.maxFullWidth, max(Self.minFullWidth, finalWidth)))
                            setSidebarMode(.full)
                        }
                    }
                }
        )
        .help("Drag to resize, collapse to icons, or hide · Double-click to toggle icons")
    }

    // MARK: - Navigation Bar

    private var navigationBar: some View {
        HStack(spacing: 6) {
            Button {
                withAnimation(.easeOut(duration: 0.16)) { setSidebarMode(sidebarMode.next) }
            } label: {
                Image(systemName: sidebarMode.iconName)
                    .foregroundStyle(sidebarMode != .hidden ? Color.accentColor : .secondary)
            }
            .help(sidebarMode.helpText)
            .contextMenu {
                Button {
                    withAnimation(.easeOut(duration: 0.16)) { setSidebarMode(.full) }
                } label: {
                    Label("Full Tab Sidebar", systemImage: sidebarMode == .full ? "checkmark" : "sidebar.left")
                }
                Button {
                    withAnimation(.easeOut(duration: 0.16)) { setSidebarMode(.icons) }
                } label: {
                    Label("Icons Only", systemImage: sidebarMode == .icons ? "checkmark" : "sidebar.squares.left")
                }
                Button {
                    withAnimation(.easeOut(duration: 0.16)) { setSidebarMode(.hidden) }
                } label: {
                    Label("Hide Tab Sidebar", systemImage: sidebarMode == .hidden ? "checkmark" : "eye.slash")
                }
            }
            .accessibilityIdentifier("browser-sidebar-toggle")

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

            Button { client.revealDownloads() } label: {
                Image(systemName: "arrow.down.circle")
            }
            .help("Show Agent Browser Downloads in Finder")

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
        .overlay(alignment: .topTrailing) {
            VStack(alignment: .trailing, spacing: 8) {
                if let prompt = client.pendingSecretPrompt {
                    AgentBrowserSaveSecretCard(
                        prompt: prompt,
                        client: client,
                        defaultProjectFolder: defaultProjectFolder,
                        defaultStudioID: defaultStudioID,
                        availableProjects: availableProjects,
                        availableStudios: availableStudios
                    )
                    .id(prompt.id)
                    .transition(.move(edge: .top).combined(with: .opacity))
                } else if let banner = client.savedSecretBanner {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                        Text(banner)
                            .font(.caption.weight(.medium))
                            .lineLimit(2)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.14), lineWidth: 1)
                    )
                    .shadow(color: .black.opacity(0.25), radius: 12, y: 4)
                    .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .padding(14)
            .animation(.spring(response: 0.28, dampingFraction: 0.86), value: client.pendingSecretPrompt?.id)
            .animation(.easeOut(duration: 0.2), value: client.savedSecretBanner)
        }
        .clipped()
    }
}

/// Floating Chrome/Safari-style prompt that appears in the top-right corner of Agent Browser
/// after a login is submitted, offering to store the credentials in Chatterbox Secrets.
struct AgentBrowserSaveSecretCard: View {
    enum ScopeChoice: Hashable {
        case everywhere
        case studio(UUID)
        case project(String)
    }

    let prompt: Companion.BrowserPendingLogin
    let client: AgentBrowserClient
    let defaultProjectFolder: String?
    let defaultStudioID: UUID?
    let availableProjects: [(name: String, folder: String)]
    let availableStudios: [(name: String, id: UUID)]

    @State private var name = ""
    @State private var variable = ""
    @State private var variableEdited = false
    @State private var username = ""
    @State private var note = ""
    @State private var revealPassword = false
    @State private var editedPassword = ""
    @State private var passwordEdited = false
    @State private var scope: ScopeChoice = .everywhere
    @State private var saveSite = true
    @State private var saveAsNew = false
    @State private var saving = false
    @State private var errorMessage: String?

    private var updatingExisting: Bool {
        prompt.isUpdate && !saveAsNew
    }

    private var canSave: Bool {
        !saving
            && !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && SecretEntry.isValidVariable(variable.trimmingCharacters(in: .whitespacesAndNewlines).uppercased())
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.accentColor.opacity(0.16))
                        .frame(width: 30, height: 30)
                    Image(systemName: "key.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(updatingExisting ? "Update in Chatterbox Secrets?" : "Save to Chatterbox Secrets?")
                        .font(.system(size: 13, weight: .semibold))
                    Text(prompt.host)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                Button {
                    client.dismissSecretPrompt()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Dismiss")
                .accessibilityLabel("Dismiss save secret prompt")
            }

            VStack(alignment: .leading, spacing: 7) {
                fieldRow("Name") {
                    TextField("Site name", text: $name)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12))
                        .onChange(of: name) { _, next in
                            if !variableEdited && !updatingExisting {
                                variable = SecretEntry.variableName(from: next)
                            }
                        }
                }

                fieldRow("User") {
                    TextField("Email or username", text: $username)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12))
                }

                fieldRow("Password") {
                    HStack(spacing: 4) {
                        if revealPassword {
                            TextField("Password", text: Binding(
                                get: { passwordEdited ? editedPassword : client.pendingPasswordForReveal() },
                                set: { editedPassword = $0; passwordEdited = true }
                            ))
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12, design: .monospaced))
                        } else {
                            HStack {
                                Text("••••••••••••")
                                    .font(.system(size: 12))
                                    .foregroundStyle(.secondary)
                                Spacer()
                            }
                            .padding(.horizontal, 7)
                            .padding(.vertical, 4)
                            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.75)
                            )
                        }
                        Button {
                            revealPassword.toggle()
                        } label: {
                            Image(systemName: revealPassword ? "eye.slash" : "eye")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .frame(width: 22, height: 22)
                        }
                        .buttonStyle(.plain)
                        .help(revealPassword ? "Hide password" : "Show or edit password")
                    }
                }

                fieldRow("Variable") {
                    HStack(spacing: 4) {
                        Text("$")
                            .font(.system(size: 12, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.secondary)
                        TextField("SITE_LOGIN", text: Binding(
                            get: { variable },
                            set: { variable = $0.uppercased(); variableEdited = true }
                        ))
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12, design: .monospaced))
                    }
                }

                fieldRow("Scope") {
                    Picker("Scope", selection: $scope) {
                        Text("All sessions").tag(ScopeChoice.everywhere)
                        if !availableStudios.isEmpty {
                            Divider()
                            ForEach(availableStudios, id: \.id) { studio in
                                Text("\(studio.name) Studio").tag(ScopeChoice.studio(studio.id))
                            }
                        }
                        if !availableProjects.isEmpty {
                            Divider()
                            ForEach(availableProjects, id: \.folder) { project in
                                Text(project.name).tag(ScopeChoice.project(project.folder))
                            }
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }

            Toggle(isOn: $saveSite) {
                Text("Link site for Agent Browser auto-login")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            .toggleStyle(.checkbox)

            if prompt.isUpdate {
                Button {
                    saveAsNew.toggle()
                    if saveAsNew {
                        variableEdited = false
                        let used = Set(SecretVault.shared.entries.map(\.variable))
                        variable = BrowserCredentialHelper.suggestedVariable(name: name, existingVariables: used)
                    } else if let existingVar = prompt.existingSecretVariable {
                        variable = existingVar
                        variableEdited = true
                    }
                } label: {
                    Text(saveAsNew
                         ? "Update existing “\(prompt.existingSecretName ?? prompt.suggestedName)” instead"
                         : "Save as a separate secret instead")
                        .font(.system(size: 11))
                        .foregroundStyle(Color.accentColor)
                }
                .buttonStyle(.plain)
            }

            if saving && RuntimeClient.usesDaemon {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("macOS may ask to allow chatterboxd — choose Always Allow.")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }
            }

            if let errorMessage {
                Text(errorMessage)
                    .font(.system(size: 11))
                    .foregroundStyle(.orange)
            }

            HStack(spacing: 8) {
                Button("Never") {
                    client.dismissSecretPrompt(neverForSite: true)
                }
                .buttonStyle(.plain)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .help("Never ask to save logins for \(prompt.host)")

                Spacer()

                Button("Not Now") {
                    client.dismissSecretPrompt(neverForSite: false)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(saving)

                Button {
                    submitSave()
                } label: {
                    if saving {
                        ProgressView().controlSize(.mini)
                            .frame(minWidth: 44)
                    } else {
                        Text(updatingExisting ? "Update" : "Save")
                            .frame(minWidth: 44)
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(!canSave)
                .accessibilityIdentifier("browser-save-secret-confirm")
            }
            .padding(.top, 2)
        }
        .padding(14)
        .frame(width: 332)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.14), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.32), radius: 18, y: 8)
        .onAppear {
            name = prompt.suggestedName
            variable = prompt.suggestedVariable
            variableEdited = prompt.isUpdate
            username = prompt.username
            note = prompt.suggestedNote
            saveAsNew = false
            if let existingID = prompt.existingSecretID,
               let existing = SecretVault.shared.entries.first(where: { $0.id == existingID }) {
                if let studio = existing.studios.first {
                    scope = .studio(studio)
                } else if let project = existing.projects.first {
                    scope = .project(project)
                } else {
                    scope = .everywhere
                }
            } else if let defaultStudioID, availableStudios.contains(where: { $0.id == defaultStudioID }) {
                scope = .studio(defaultStudioID)
            } else if let defaultProjectFolder, availableProjects.contains(where: { $0.folder == defaultProjectFolder }) {
                scope = .project(defaultProjectFolder)
            } else {
                scope = .everywhere
            }
        }
    }

    @ViewBuilder
    private func fieldRow<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 58, alignment: .trailing)
            content()
        }
    }

    private func submitSave() {
        saving = true
        errorMessage = nil
        let projects: [String]
        let studios: [UUID]
        switch scope {
        case .everywhere:
            projects = []
            studios = []
        case .studio(let id):
            projects = []
            studios = [id]
        case .project(let folder):
            projects = [folder]
            studios = []
        }
        let overridePw = passwordEdited ? editedPassword : nil
        let updateID = updatingExisting ? prompt.existingSecretID : nil
        Task {
            do {
                _ = try await client.savePendingSecret(
                    name: name,
                    variable: variable,
                    username: username,
                    note: note,
                    projects: projects,
                    studios: studios,
                    updateExistingID: updateID,
                    saveSite: saveSite,
                    passwordOverride: overridePw
                )
            } catch {
                errorMessage = error.localizedDescription
                saving = false
            }
        }
    }
}

/// The Agent Browser's tab list (Shelby, 2026-12-08): the chat you're in on top and open, other
/// chats' tabs closed, everything else folded at the bottom (BrowserTabListLayout); no group
/// colors, and the tab that's showing in solid accent blue. Its own view so a test can render it
/// without a browser (tests/agent-browser-tabs).
struct AgentBrowserTabSidebar: View {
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
private final class BrowserFaviconCache {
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

private struct BrowserTabFavicon: View {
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

private struct AgentBrowserCompactTabTile: View {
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
private struct AgentBrowserSidebarTabRow: View {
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

    private func syncContainerMetrics() {
        let size = bounds.size
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        Task { @MainActor [weak client] in
            client?.updateFitContainerSize(size, backingScale: scale)
        }
    }

    override func layout() {
        super.layout()
        syncContainerMetrics()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        syncContainerMetrics()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        syncContainerMetrics()
    }

    private func renderedRect() -> NSRect {
        let imgSize = frameImage?.size ?? viewportSize
        guard imgSize.width > 0, imgSize.height > 0, bounds.width > 0, bounds.height > 0 else { return bounds }
        let scale = min(bounds.width / imgSize.width, bounds.height / imgSize.height)
        let w = imgSize.width * scale
        let h = imgSize.height * scale
        // Snap exact-fit frames to bounds so 1 physical image pixel maps 1:1 to 1 Retina pixel.
        if abs(w - bounds.width) <= 1.5, abs(h - bounds.height) <= 1.5 { return bounds }
        return NSRect(x: floor((bounds.width - w) / 2), y: floor((bounds.height - h) / 2), width: round(w), height: round(h))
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

/// Floating Picture-in-Picture hover preview of the session's persistent Agent Browser tab.
///
/// Streams live CDP frames over the top-right corner of the chat without disturbing the browser's
/// 1440×960 layout viewport. Shown on hovering the header browser icon; clicking anywhere on the
/// preview expands into full screen, and mousing out hides it again.
struct AgentBrowserPiPView: View {
    let sessionID: UUID
    var sessionTitleLookup: ((UUID) -> String?)? = nil
    var width: CGFloat = 384
    let onExpand: () -> Void
    var onHoverChange: ((Bool) -> Void)? = nil

    @State private var client = AgentBrowserClient.shared
    @State private var isHovered = false
    @State private var cursorPushed = false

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
                Color.black.opacity(0.32)
                    .allowsHitTesting(false)
                    .transition(.opacity)

                Label("Open to Full Screen", systemImage: "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Capsule().fill(Color.black.opacity(0.68)))
                    .overlay(Capsule().strokeBorder(Color.white.opacity(0.26), lineWidth: 1))
                    .shadow(color: .black.opacity(0.4), radius: 10, y: 2)
                    .allowsHitTesting(false)
                    .accessibilityIdentifier("browser-pip-expand")
                    .transition(.scale(scale: 0.96).combined(with: .opacity))

                if !displayCaption.isEmpty {
                    VStack {
                        Spacer()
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
                    .padding(8)
                    .allowsHitTesting(false)
                    .transition(.opacity)
                }
            }
        }
        .frame(width: width, height: height)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.white.opacity(isHovered ? 0.24 : 0.14), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.45), radius: 20, y: 8)
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .onTapGesture(perform: onExpand)
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.15)) { isHovered = hovering }
            if hovering && !cursorPushed {
                NSCursor.pointingHand.push()
                cursorPushed = true
            } else if !hovering && cursorPushed {
                NSCursor.pop()
                cursorPushed = false
            }
            onHoverChange?(hovering)
        }
        .help("Click anywhere to open Agent Browser in full screen")
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Agent Browser preview — click to open full screen")
        .accessibilityAddTraits(.isButton)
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
            if cursorPushed {
                NSCursor.pop()
                cursorPushed = false
            }
            client.detach()
        }
    }
}
