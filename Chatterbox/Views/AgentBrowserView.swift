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
                client.showSessionTab(sid)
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
                    AgentBrowserLiveViewport(
                        client: client,
                        onFocusAddressBar: { urlFocused = true }
                    )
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
                        Image(systemName: client.savedBannerIsGood ? "checkmark.circle.fill" : "info.circle.fill")
                            .foregroundStyle(client.savedBannerIsGood ? Color.green : Color.secondary)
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

/// Isolates `client.currentFrame` observation to a leaf view so 15–30 fps screencast frames
/// never rebuild `AgentBrowserView`'s navigation bar or 923-line tab sidebar.
private struct AgentBrowserLiveViewport: View {
    let client: AgentBrowserClient
    let onFocusAddressBar: () -> Void

    var body: some View {
        ZStack {
            AgentBrowserCanvasView(
                client: client,
                frame: client.currentFrame,
                viewportSize: CGSize(width: client.viewportWidth, height: client.viewportHeight),
                onFocusAddressBar: onFocusAddressBar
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

/// The Agent Browser's tab list (Shelby, 2026-12-08): the chat you're in on top and open, other
/// chats' tabs closed, everything else folded at the bottom (BrowserTabListLayout); no group
/// colors, and the tab that's showing in solid accent blue. Its own view so a test can render it
/// without a browser (tests/agent-browser-tabs).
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
        let sizeChanged = nsView.viewportSize != viewportSize
        nsView.viewportSize = viewportSize
        if nsView.frameImage !== frame || sizeChanged {
            nsView.updateFrame(frame)
        }
    }
}

/// The live page in the Mac pane. Internal so tests/browser-taps can click it.
final class AgentBrowserNSView: NSView {
    weak var client: AgentBrowserClient?
    var onFocusAddressBar: (() -> Void)?
    var frameImage: NSImage?
    var viewportSize: CGSize = CGSize(width: 1440, height: 960)
    private let imageLayer = CALayer()
    private var tracking: NSTrackingArea?
    private var pressedButtonsMask = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configureLayers()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configureLayers()
    }

    private func configureLayers() {
        wantsLayer = true
        clipsToBounds = true
        layer?.backgroundColor = NSColor(white: 0.08, alpha: 1).cgColor
        imageLayer.contentsGravity = .resize
        imageLayer.magnificationFilter = .trilinear
        imageLayer.minificationFilter = .trilinear
        layer?.addSublayer(imageLayer)
    }

    func updateFrame(_ image: NSImage?) {
        frameImage = image
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let image, let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            imageLayer.contents = cg
            imageLayer.frame = renderedRect()
        } else {
            imageLayer.contents = nil
        }
        CATransaction.commit()
    }

    override var acceptsFirstResponder: Bool { true }
    /// The click that brings Chatterbox forward also reaches the page, as in any browser.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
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
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.frame = renderedRect()
        CATransaction.commit()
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
        // Rendered directly via GPU-composited `imageLayer.contents` (CGImage).
    }

    /// `clamped`: the nearest point on the page for one outside it. A drag that leaves the page still
    /// has to let go of it, or the page thinks the button is held and ignores the next clicks.
    private func cdpPoint(for event: NSEvent, clamped: Bool = false) -> (Double, Double)? {
        let local = convert(event.locationInWindow, from: nil)
        let dest = renderedRect()
        guard dest.width > 0, dest.height > 0 else { return nil }
        var nx = (local.x - dest.minX) / dest.width
        // AppKit Y is bottom-up; CDP Y is top-down.
        var ny = 1.0 - ((local.y - dest.minY) / dest.height)
        if clamped { nx = min(max(nx, 0), 1); ny = min(max(ny, 0), 1) }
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
        guard let (x, y) = cdpPoint(for: event) else { return }
        point(at: x, y, event)
        pressedButtonsMask |= 1
        client?.dispatchMouse(type: "mousePressed", x: x, y: y, button: "left", buttons: pressedButtonsMask, clickCount: max(1, event.clickCount), modifiers: cdpModifiers(event.modifierFlags))
    }

    override func mouseUp(with event: NSEvent) {
        guard pressedButtonsMask & 1 != 0 else { return }
        pressedButtonsMask &= ~1
        guard let (x, y) = cdpPoint(for: event, clamped: true) else { return }
        client?.dispatchMouse(type: "mouseReleased", x: x, y: y, button: "left", buttons: pressedButtonsMask, clickCount: max(1, event.clickCount), modifiers: cdpModifiers(event.modifierFlags))
    }

    override func mouseDragged(with event: NSEvent) {
        guard let (x, y) = cdpPoint(for: event) else { return }
        client?.dispatchMouse(type: "mouseMoved", x: x, y: y, button: "left", buttons: pressedButtonsMask, modifiers: cdpModifiers(event.modifierFlags))
    }

    override func rightMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        guard let (x, y) = cdpPoint(for: event) else { return }
        point(at: x, y, event)
        pressedButtonsMask |= 2
        client?.dispatchMouse(type: "mousePressed", x: x, y: y, button: "right", buttons: pressedButtonsMask, clickCount: max(1, event.clickCount), modifiers: cdpModifiers(event.modifierFlags))
    }

    override func rightMouseUp(with event: NSEvent) {
        guard pressedButtonsMask & 2 != 0 else { return }
        pressedButtonsMask &= ~2
        guard let (x, y) = cdpPoint(for: event, clamped: true) else { return }
        client?.dispatchMouse(type: "mouseReleased", x: x, y: y, button: "right", buttons: pressedButtonsMask, clickCount: max(1, event.clickCount), modifiers: cdpModifiers(event.modifierFlags))
    }

    override func rightMouseDragged(with event: NSEvent) {
        guard let (x, y) = cdpPoint(for: event) else { return }
        client?.dispatchMouse(type: "mouseMoved", x: x, y: y, button: "right", buttons: pressedButtonsMask, modifiers: cdpModifiers(event.modifierFlags))
    }

    override func otherMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        guard let (x, y) = cdpPoint(for: event) else { return }
        point(at: x, y, event)
        pressedButtonsMask |= 4
        client?.dispatchMouse(type: "mousePressed", x: x, y: y, button: "middle", buttons: pressedButtonsMask, clickCount: max(1, event.clickCount), modifiers: cdpModifiers(event.modifierFlags))
    }

    override func otherMouseUp(with event: NSEvent) {
        guard pressedButtonsMask & 4 != 0 else { return }
        pressedButtonsMask &= ~4
        guard let (x, y) = cdpPoint(for: event, clamped: true) else { return }
        client?.dispatchMouse(type: "mouseReleased", x: x, y: y, button: "middle", buttons: pressedButtonsMask, clickCount: max(1, event.clickCount), modifiers: cdpModifiers(event.modifierFlags))
    }

    /// Moves the page's pointer under the cursor before a press, when it isn't there already (the
    /// first click after coming back from another app): menus that open on hover need it.
    private func point(at x: Double, _ y: Double, _ event: NSEvent) {
        client?.dispatchMouse(type: "mouseMoved", x: x, y: y, button: "none", buttons: pressedButtonsMask, modifiers: cdpModifiers(event.modifierFlags))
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
