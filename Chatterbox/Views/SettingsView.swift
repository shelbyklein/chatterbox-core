import SwiftUI

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var detectedCodex: String?
    @State private var detectedAgy: String?
    @State private var detectedAWS: String?
    @AppStorage("agyPath") private var agyPath = ""
    @AppStorage("geminiDefaultModel") private var geminiDefaultModel = ""
    @AppStorage("geminiDefaultEffort") private var geminiDefaultEffort = ""
    @AppStorage("geminiDefaultMode") private var geminiDefaultMode = PermissionModes.defaultGemini
    @AppStorage(BedrockModels.profileKey) private var bedrockProfile = ""
    @AppStorage(BedrockModels.regionKey) private var bedrockRegion = ""
    @State private var detectedClaude: String?

    @AppStorage("defaultBackend") private var defaultBackend = Backend.claude
    @AppStorage("notifyNeeds") private var notifyNeeds = true
    @AppStorage("notifyReplies") private var notifyReplies = true
    @AppStorage("notifySound") private var notifySound = true
    @AppStorage("notifyBadge") private var notifyBadge = true
    @AppStorage("defaultModel") private var defaultModel = "default"
    @AppStorage("defaultEffort") private var defaultEffort = ""
    @AppStorage("codexDefaultModel") private var codexDefaultModel = ""
    @AppStorage("codexDefaultEffort") private var codexDefaultEffort = ""
    @AppStorage("showAllCodexModels") private var showAllCodexModels = false
    @AppStorage("defaultPersonality") private var defaultPersonality = Personality.friendly
    @AppStorage("claudePath") private var claudePath = ""
    @AppStorage("codexPath") private var codexPath = ""
    @AppStorage("codexFolder") private var codexFolder = NSHomeDirectory()
    @AppStorage("claudeDefaultMode") private var claudeDefaultMode = PermissionModes.defaultClaude
    @AppStorage("codexDefaultMode") private var codexDefaultMode = PermissionModes.defaultCodex
    @AppStorage(AppModel.keepRepliesRunningKey) private var keepRepliesRunning = true
    @AppStorage(KeepAwake.key) private var keepAwake = true
    @AppStorage("showMenuBarIcon") private var showsMenuBarIcon = true
    @AppStorage(ChatSession.remoteControlKey) private var remoteControl = false
    @AppStorage(SendDelayPreference.enabledKey) private var sendDelayEnabled = false
    @AppStorage(SendDelayPreference.secondsKey) private var sendDelaySeconds = SendDelayPreference.defaultSeconds
    @AppStorage(SendDelayPreference.styleKey) private var sendDelayStyleRaw = SendDelayPreference.defaultStyle.rawValue
    @AppStorage(QueueAnimationPreference.styleKey) private var queueAnimationStyleRaw = QueueAnimationPreference.defaultStyle.rawValue

    /// Settings' pages, listed down the left of the window.
    enum Page: String, CaseIterable, Identifiable {
        case notifications, pins, models, newChats, behavior, appearance, instructions, contextTags, skills, mcpServers, connectors, secrets, plugins, agentBrowser, iPhone, usage, diagnostics, agents, whatsNew
        var id: String { rawValue }
        var title: String {
            switch self {
            case .pins: "Pins"
            case .notifications: "Notifications"
            case .models: "Models"
            case .newChats: "New Sessions"
            case .behavior: "Behavior"
            case .appearance: "Appearance"
            case .instructions: "Instructions"
            case .contextTags: "Playbooks"
            case .skills: "Skills"
            case .mcpServers: "MCP Servers"
            case .connectors: "Connectors"
            case .secrets: "Secrets"
            case .agentBrowser: "Agent Browser"
            case .plugins: "Plugins"
            case .iPhone: "iPhone"
            case .usage: "Usage"
            case .diagnostics: "Diagnostics"
            case .agents: "Model Providers"
            case .whatsNew: "What's New"
            }
        }
        var icon: String {
            switch self {
            case .pins: "pin"
            case .notifications: "bell.badge"
            case .models: "cpu"
            case .newChats: "square.and.pencil"
            case .behavior: "switch.2"
            case .appearance: "textformat.size"
            case .instructions: "text.book.closed"
            case .contextTags: "books.vertical"
            case .skills: "wand.and.stars"
            case .mcpServers: "wrench.and.screwdriver"
            case .connectors: "link.circle"
            case .secrets: "key"
            case .agentBrowser: "globe"
            case .plugins: "puzzlepiece.extension"
            case .iPhone: "iphone"
            case .usage: "chart.bar.xaxis"
            case .diagnostics: "stethoscope"
            case .agents: "terminal"
            case .whatsNew: "sparkles"
            }
        }
        /// Grouped in the list: everyday settings, then integrations, then the technical ones.
        static var groups: [(String?, [Page])] {
            let everyday: [Page] = [.notifications, .models, .newChats, .behavior, .appearance, .instructions]
            return [(nil, everyday), ("Connections", [.contextTags, .skills, .mcpServers, .connectors, .secrets, .plugins, .agentBrowser, .iPhone]), ("Advanced", [.usage, .agents, .diagnostics]), (nil, [.whatsNew])]
        }
    }
    @AppStorage("settingsPage") private var pageName = Page.notifications.rawValue
    @AppStorage(Theme.backgroundKey) private var themeBackground = "standard"
    private var page: Page {
        if pageName == "tools" { return .mcpServers }
        return Page(rawValue: pageName) ?? .notifications
    }

    var body: some View {
        HStack(spacing: 0) {
            List(selection: Binding(get: { page }, set: { if let new = $0 { pageName = new.rawValue } })) {
                ForEach(Page.groups, id: \.0) { group in
                    Section {
                        ForEach(group.1) { page in
                            Label(page.title, systemImage: page.icon).tag(page)
                        }
                    } header: {
                        if let title = group.0 { Text(title) }
                    }
                }
            }
            .listStyle(.sidebar)
            // The theme's sidebar shade, as the chat sidebar has (Settings → Appearance).
            .scrollContentBackground(Theme.sidebar(themeBackground) == nil ? .automatic : .hidden)
            .background(Theme.sidebar(themeBackground) ?? Color.clear)
            .frame(width: 230)
            Divider()
            VStack(spacing: 0) {
                // The page's name, and Done (Esc), above its settings, never over them.
                HStack {
                    Text(page.title).font(.title2.weight(.semibold))
                    Spacer()
                    Button("Done") { model.showingSettings = false }
                        .keyboardShortcut(.cancelAction)
                }
                .padding(.horizontal, 28)
                .padding(.top, 18)
                .padding(.bottom, 4)
                pageView
            }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                // The page sits on the theme's background, not a gray form backdrop.
                .scrollContentBackground(Theme.background(themeBackground) == nil ? .automatic : .hidden)
                .background(Theme.background(themeBackground) ?? Color.clear)
                .id(page)
        }
    }

    @ViewBuilder private var pageView: some View {
        switch page {
        case .pins: PinsSettingsView()
        case .mcpServers: MCPServersSettingsView()
        case .connectors: ConnectorsSettingsView()
        case .whatsNew: ChangelogList()
        case .notifications: notificationsPane
        case .models: modelsPane
        case .newChats: newChatsPane
        case .behavior: behaviorPane
        case .appearance: AppearanceSettingsView()
        case .instructions: InstructionsSettingsView()
        case .contextTags: ContextTagsSettingsView()
        case .skills: SkillsDirectoryView()
        case .secrets: SecretsSettingsView()
        case .agentBrowser: BrowserCleanupSettings(send: AgentBrowserClient.shared.tabLibrary)
        case .plugins: PluginsSettingsView()
        case .iPhone: CompanionSettingsView()
        case .usage: usagePane
        case .diagnostics: diagnosticsPane
        case .agents: agentsPane
        }
    }

    private var notificationsPane: some View {
        Form {
            Section {
                Toggle("When an agent needs you", isOn: $notifyNeeds)
                Toggle("When a reply finishes", isOn: $notifyReplies)
                Toggle("Play a sound", isOn: $notifySound)
                Toggle("Show a badge on the Dock icon", isOn: $notifyBadge)
            } header: {
                Text("Notifications")
            } footer: {
                Text("Only while you're away from the session: Chatterbox isn't frontmost, or a different session is open. Approvals can be allowed or denied right from the notification.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(WideFormStyle())
        .frame(maxWidth: .infinity)
    }

    private var modelsPane: some View {
        Form {
            Section {
                defaultModelPicker(title: "Claude", icon: "sparkle", options: claudeOptions,
                                   model: Binding(get: { ClaudeModels.shared.info(defaultModel).value }, set: {
                                       defaultModel = $0
                                       if !ClaudeModels.shared.info($0).efforts.contains(defaultEffort) { defaultEffort = "" }
                                   }),
                                   effort: $defaultEffort,
                                   efforts: ClaudeModels.shared.info(defaultModel).efforts)
                defaultModelPicker(title: "Codex", icon: "terminal", options: codexOptions,
                                   model: Binding(get: { codexDefaultModel }, set: { codexDefaultModel = $0; codexDefaultEffort = "" }),
                                   effort: $codexDefaultEffort,
                                   efforts: CodexAppServer.shared.models.first { $0.model == codexDefaultModel }?.efforts
                                       ?? CodexAppServer.shared.models.first(where: \.isDefault)?.efforts ?? [])
                defaultModelPicker(title: "Gemini", icon: "sparkles",
                                   options: [ModelChoice(id: "", name: "Gemini's default", detail: GeminiModels.shared.name(nil))]
                                       + GeminiModels.shared.models.map { ModelChoice(id: $0.id, name: $0.name, detail: "") },
                                   model: $geminiDefaultModel, effort: $geminiDefaultEffort, efforts: GeminiModels.shared.efforts)
            } header: {
                Text("Default models")
            } footer: {
                Text("What a new session starts with until you've picked a model in that kind of session (Chats, Hubs, projects); after that, each starts on what you last used there.")
                    .font(.caption).foregroundStyle(.secondary)
            }

        }
        .formStyle(WideFormStyle())
        .frame(maxWidth: .infinity)
        .task { await CodexAppServer.shared.refreshModelsIfStale(force: false) }
        .task { await ClaudeModels.shared.refresh(force: false) }
        .task { await GeminiModels.shared.refresh(force: false) }
    }

    private var newChatsPane: some View {
        Form {
            Section("New sessions") {
                Picker("Model", selection: $defaultBackend) {
                    ForEach(Backend.allCases) { Text($0.label).tag($0) }
                }
                Picker("Tone", selection: $defaultPersonality) {
                    ForEach(Personality.allCases) { Text($0.label).tag($0) }
                }
                LabeledContent("Working folder") {
                    Button((codexFolder as NSString).abbreviatingWithTildeInPath) {
                        if let path = FolderPicker.choose(startingAt: codexFolder, message: "Choose where sessions without a project work") { codexFolder = path }
                    }
                }
                .help("Where Claude Code and Codex work in sessions that aren't bound to a project folder.")
                Picker("Claude permissions", selection: $claudeDefaultMode) {
                    ForEach(PermissionModes.claude) { Text($0.title).tag($0.id) }
                }
                Picker("Codex permissions", selection: $codexDefaultMode) {
                    ForEach(PermissionModes.codex) { Text($0.title).tag($0.id) }
                }
                Picker("Gemini permissions", selection: $geminiDefaultMode) {
                    ForEach(PermissionModes.gemini) { Text($0.title).tag($0.id) }
                }
            }
        }
        .formStyle(WideFormStyle())
        .frame(maxWidth: .infinity)
    }

    private var behaviorPane: some View {
        Form {
            Section {
                Toggle("Remote Control for Claude sessions", isOn: $remoteControl)
                    .help("Claude sessions you use can be read and continued on claude.ai and in the Claude app, while Chatterbox is open. Turn it on or off for one session from its toolbar.")
                Toggle("Keep replies running after Chatterbox quits", isOn: $keepRepliesRunning)
                Toggle("Show Chatterbox in the menu bar", isOn: $showsMenuBarIcon)
                    .help("An icon at the top right of the screen that shows when a chat waits on you or has a new reply, and lists your chats.")
                Toggle("Keep this Mac awake while Chatterbox is open", isOn: $keepAwake)
                    .onChange(of: keepAwake) { KeepAwake.shared.apply() }
                    .help("So your phone can reach it, and agents and automations keep running. The display still sleeps; closing a laptop's lid still puts it to sleep.")
            } footer: {
                Text(keepRepliesRunning
                     ? "A reply in progress finishes in the background and is waiting when you reopen Chatterbox, along with any question it asked."
                     : "Quitting stops any reply in progress.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section {
                let reader = ReaderStyleSettings().style
                Toggle("Delay sending prompts", isOn: $sendDelayEnabled)
                if sendDelayEnabled {
                    let chosenStyle = SendDelayPreference.style(for: sendDelayStyleRaw)
                    Stepper("Wait \(sendDelaySeconds) second\(sendDelaySeconds == 1 ? "" : "s") before sending",
                            value: $sendDelaySeconds, in: SendDelayPreference.range)
                    Picker("Countdown style", selection: $sendDelayStyleRaw) {
                        ForEach(SendDelayStyle.allCases) { style in
                            Text(style.label).tag(style.rawValue)
                        }
                    }
                    Text(chosenStyle.summary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    SendDelayStylePreview(
                        style: chosenStyle,
                        durationSeconds: sendDelaySeconds,
                        bubbleColor: reader.color(for: .claude),
                        fillOpacity: reader.bubbleStrength,
                        cornerRadius: 14,
                        solidBubble: false
                    )
                }
                let chosenQueueStyle = QueueAnimationPreference.style(for: queueAnimationStyleRaw)
                Picker("Queue animation", selection: $queueAnimationStyleRaw) {
                    ForEach(QueueAnimationStyle.allCases) { style in
                        Text(style.label).tag(style.rawValue)
                    }
                }
                Text(chosenQueueStyle.summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                QueueAnimationStylePreview(
                    style: chosenQueueStyle,
                    accent: reader.queuedColor
                )
            } header: {
                Text("Sending")
            } footer: {
                Text("Delay sending holds each prompt for a few seconds to combine or edit; Queue animation shows visual feedback whenever a prompt enters the waiting queue.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(WideFormStyle())
        .frame(maxWidth: .infinity)
    }

    private var usagePane: some View {
        Form {
            Section { AccountUsageView() }
        }
        .formStyle(WideFormStyle())
        .frame(maxWidth: .infinity)
    }

    private var diagnosticsPane: some View {
        Form {
            BackgroundServiceSection()
            DiagnosticsSection()
        }
        .formStyle(WideFormStyle())
        .frame(maxWidth: .infinity)
    }

    private var agentsPane: some View {
        Form {
            Section {
                LabeledContent("Signed in") {
                    HStack(spacing: 8) {
                        if ClaudeModels.shared.switchingAccount {
                            ProgressView().controlSize(.small)
                            Text("Waiting for browser sign-in\u{2026}").foregroundStyle(.secondary)
                        } else if let email = ClaudeModels.shared.accountEmail {
                            Text(email + (ClaudeModels.shared.plan.map { " (\($0))" } ?? ""))
                                .textSelection(.enabled)
                            Text("Primary")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(Color.accentColor.opacity(0.16), in: Capsule())
                                .foregroundStyle(Color.accentColor)
                        } else {
                            Text(ClaudeModels.shared.statusMessage ?? "Checking\u{2026}").foregroundStyle(.secondary)
                        }
                    }
                }
                LabeledContent("Account") {
                    HStack(spacing: 8) {
                        Button(ClaudeModels.shared.switchingAccount ? "Signing in\u{2026}" : "Switch Account\u{2026}") {
                            Task {
                                if await ClaudeModels.shared.switchAccount() {
                                    await applyClaudeAccountChange()
                                }
                            }
                        }
                        .disabled(ClaudeModels.shared.switchingAccount)
                        Button("Refresh") {
                            Task {
                                let changed = await ClaudeModels.shared.refreshAccount(force: true)
                                if changed { await applyClaudeAccountChange() }
                            }
                        }
                        .disabled(ClaudeModels.shared.refreshingAccount || ClaudeModels.shared.switchingAccount)
                    }
                }
                TextField("claude path", text: $claudePath, prompt: Text(detectedClaude ?? "Auto-detect"))
            } header: {
                Text("Claude Code")
            } footer: {
                Text(detectedClaude == nil
                     ? "Couldn't find the `claude` command. Install Claude Code, or enter its full path."
                     : "Uses your installed Claude Code, its settings, and your primary Claude subscription. Switching accounts opens Claude in your browser and restarts idle Claude sessions automatically.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .task { _ = await ClaudeModels.shared.refreshAccount() }


            Section {
                TextField("codex path", text: $codexPath, prompt: Text(detectedCodex ?? "Auto-detect"))
            } header: {
                Text("Codex")
            } footer: {
                Text(detectedCodex == nil
                     ? "Couldn't find the `codex` command. Install the Codex CLI, or enter its full path."
                     : "Uses your installed Codex CLI, its config, and your ChatGPT sign-in. Codex asks before running commands that need approval.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                TextField("agy path", text: $agyPath, prompt: Text(detectedAgy ?? "Auto-detect"))
            } header: {
                Text("Gemini")
            } footer: {
                Text(detectedAgy == nil
                     ? "Couldn't find the `agy` command. Install Antigravity CLI (antigravity.google/cli), or enter its full path."
                     : "Uses your installed Antigravity CLI (`agy`) and your Google sign-in. To switch accounts, use Switch beside Gemini in Settings → Usage.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                Toggle("Show Bedrock in model picker", isOn: Binding(
                    get: { BedrockModels.enabled },
                    set: { AppPreferences.defaults.set($0, forKey: BedrockModels.enabledKey) }
                ))
                TextField("AWS profile", text: $bedrockProfile, prompt: Text(BedrockModels.defaultProfile))
                TextField("AWS region", text: $bedrockRegion, prompt: Text(BedrockModels.region))
                LabeledContent("Models") {
                    HStack(spacing: 8) {
                        if BedrockModels.shared.refreshing {
                            ProgressView().controlSize(.small)
                        } else {
                            Text(BedrockModels.shared.loadedLive ? "\(BedrockModels.shared.models.count) active in \(BedrockModels.region)" : "Not refreshed yet")
                                .foregroundStyle(.secondary)
                        }
                        Button("Refresh") { Task { await BedrockModels.shared.refresh(force: true) } }
                            .controlSize(.small)
                    }
                }
            } header: {
                Text("Amazon Bedrock")
            } footer: {
                Text(detectedAWS == nil
                     ? "Couldn't find the `aws` command. Install AWS CLI v2 and run `aws login --profile \(BedrockModels.profile)`."
                     : "Claude models run natively via Claude Code (`CLAUDE_CODE_USE_BEDROCK=1`); Amazon Nova, Llama, DeepSeek and other Bedrock models run through Chatterbox's local Converse bridge using your AWS CLI profile.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(WideFormStyle())
        .frame(maxWidth: .infinity)
        .task(id: codexPath) {
            if detectedCodex != nil || !codexPath.isEmpty { try? await Task.sleep(for: .milliseconds(300)) }
            guard !Task.isCancelled else { return }
            detectedCodex = await Task.detached(priority: .utility) { CodexAppServer.locateBinary() }.value
        }
        .task(id: agyPath) {
            if detectedAgy != nil || !agyPath.isEmpty { try? await Task.sleep(for: .milliseconds(300)) }
            guard !Task.isCancelled else { return }
            detectedAgy = await Task.detached(priority: .utility) { GeminiACPProcess.locateBinary() }.value
        }
        .task {
            detectedAWS = await Task.detached(priority: .utility) { BedrockModels.locateAWSBinary() }.value
            await BedrockModels.shared.refresh()
        }
        .task(id: claudePath) {
            if detectedClaude != nil || !claudePath.isEmpty { try? await Task.sleep(for: .milliseconds(300)) }
            guard !Task.isCancelled else { return }
            detectedClaude = await Task.detached(priority: .utility) { ClaudeCodeProcess.locateBinary() }.value
            guard !Task.isCancelled else { return }
            await ClaudeModels.shared.refresh(force: !claudePath.isEmpty)
        }
    }

    /// The signed-in Claude account changed (AccountSwitching, shared with Usage).
    private func applyClaudeAccountChange() async { await AccountSwitching.claudeChanged(model) }



    /// A model in the default-model picker: its id, name, and a line about it.
    private struct ModelChoice: Identifiable {
        var id: String
        var name: String
        var detail: String
        /// A heading this choice starts under, when it differs from the one before.
        var group: String? = nil
    }

    private var claudeOptions: [ModelChoice] { claudeChoices(including: defaultModel) }

    /// Claude's current models: the newest of each family (Opus 5.5, not 4.8), plus Default.
    /// An older one shows only when it's the one already chosen.
    private func claudeChoices(including selected: String) -> [ModelChoice] {
        let catalog = ClaudeModels.shared
        let current = catalog.info(selected)
        let models = catalog.models.contains { $0.value == current.value } ? catalog.models : [current] + catalog.models
        return ClaudeModels.partition(models, including: current.value).current
            .map { ModelChoice(id: $0.value, name: $0.fullName, detail: $0.summary) }
    }

    /// "GPT-6.1-Sol" → ("Sol", 6.1); "GPT-5.5" → ("", 5.5).

    /// "Opus 4.8" → ("Opus", 4.8); nil for names like "Default (recommended)".
    private static func familyAndVersion(_ name: String) -> (String, Double)? {
        let parts = name.split(separator: " ")
        guard parts.count == 2, let version = Double(parts[1]) else { return nil }
        return (String(parts[0]), version)
    }

    private var codexOptions: [ModelChoice] { codexChoices(including: codexDefaultModel) }

    /// Codex's models, tidied (CodexModelCatalog): GPT, then Claude through the proxy; older
    /// versions only with Show all models. The chosen one always shows.
    private func codexChoices(including codexDefaultModel: String) -> [ModelChoice] {
        let entries = CodexModelCatalog.entries(CodexAppServer.shared.models, chosen: codexDefaultModel)
            .filter { showAllCodexModels || $0.isCurrent || $0.model.model == codexDefaultModel }
        let models = entries.map(\.model)
        let fallback = CodexAppServer.shared.models.first(where: \.isDefault).map { CodexModelCatalog.name($0.model, models: CodexAppServer.shared.models) }
        var choices = [ModelChoice(id: "", name: "Codex's default", detail: fallback.map { "Currently \($0); follows Codex if that changes" } ?? "Whatever Codex picks")]
        choices += entries.map { entry in
            ModelChoice(id: entry.model.model, name: entry.name,
                        detail: entry.model.isDefault ? "Codex's default right now" : "",
                        group: entry.isClaude ? "Claude" : "GPT")
        }
        if !codexDefaultModel.isEmpty, !models.contains(where: { $0.model == codexDefaultModel }) {
            choices.append(ModelChoice(id: codexDefaultModel, name: codexDefaultModel, detail: "Not in Codex's list right now"))
        }
        return choices
    }


    /// One agent's default: its models as a list to pick from, then effort as a row of buttons.
    private func defaultModelPicker(title: String, icon: String, options: [ModelChoice], model: Binding<String>,
                                    effort: Binding<String>, efforts: [String]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(title, systemImage: icon).font(.headline)
            if options.isEmpty {
                Text("Models show up once \(title) has started.").font(.caption).foregroundStyle(.secondary)
            }
            VStack(spacing: 0) {
                ForEach(Array(options.enumerated()), id: \.element.id) { index, option in
                    if let group = option.group, index == 0 || options[index - 1].group != group {
                        Text(group).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 8).padding(.top, index == 0 ? 2 : 10).padding(.bottom, 2)
                    }
                    Button { model.wrappedValue = option.id } label: {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Image(systemName: model.wrappedValue == option.id ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(model.wrappedValue == option.id ? Color.primary : Color.secondary)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(option.name)
                                if !option.detail.isEmpty { Text(option.detail).font(.caption).foregroundStyle(.secondary) }
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.vertical, 5)
                        .padding(.horizontal, 8)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(model.wrappedValue == option.id ? 0.08 : 0)))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            if title == "Codex" {
                Toggle("Show all models", isOn: $showAllCodexModels)
                    .font(.caption).padding(.horizontal, 8)
                    .help("Older and dated versions, and models Codex hides from its own picker")
            }
            if !efforts.isEmpty {
                Picker("Effort", selection: effort) {
                    Text("Default").tag("")
                    ForEach(efforts, id: \.self) { Text(ChatView.effortLabel($0)).tag($0) }
                }
                .pickerStyle(.segmented)
            }
        }
        .padding(.vertical, 4)
    }
}

/// Settings in the main window, in the chat's place (⌘,). Done, Esc, or picking a chat
/// goes back.
struct SettingsPage: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        SettingsView()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Theme.currentBackground ?? Color.clear)
            // Done is in the page's header (SettingsView); the window's toolbar is AppKit's.
    }
}

/// Each preview opens the same symbol chooser. Changes apply to the live Mac toolbar.
struct ViewIconControls: View {
    @State private var editing: MacToolbarView?
    private let icons = MacViewIcons.shared

    var body: some View {
        HStack(spacing: 6) {
            ForEach(MacToolbarView.allCases) { view in
                Button { editing = view } label: {
                    VStack(spacing: 6) {
                        Image(systemName: icons.icon(for: view))
                            .font(.system(size: 18, weight: .medium))
                            .frame(height: 22)
                        HStack(spacing: 4) {
                            Text(view.title).lineLimit(1)
                            Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold))
                        }
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 7)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Choose the icon for \(view.title)")
                .accessibilityLabel("Change \(view.title) icon")
                .accessibilityValue(icons.icon(for: view))
                .popover(isPresented: Binding(get: { editing == view }, set: { if !$0 { editing = nil } })) {
                    ViewIconPicker(view: view)
                }
            }
        }
    }
}

struct ViewIconPicker: View {
    let view: MacToolbarView
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var hovered: String?
    private let icons = MacViewIcons.shared
    private static let symbols = [
        "waveform.path", "atom", "bubble.left", "person.2", "lamp.desk", "square.grid.2x2", "sidebar.left",
        "waveform", "chart.bar", "bolt", "flame", "bell", "clock", "heart",
        "circle.hexagongrid", "square.stack.3d.up", "folder", "tray.2", "globe", "network", "cube",
        "bubble.left.and.bubble.right", "message", "ellipsis.bubble", "text.bubble", "quote.bubble", "paperplane", "envelope",
        "person", "person.2.circle", "person.3", "brain", "cpu", "sparkles", "terminal",
        "checklist", "list.bullet", "rectangle.3.group", "calendar", "star", "flag", "bookmark"
    ].filter { MacViewIcons.available($0) }

    private var choices: [String] {
        let name = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let current = icons.icon(for: view)
        var list = Self.symbols
        if !list.contains(current) { list.insert(current, at: 0) }
        guard !name.isEmpty else { return list }
        let matches = list.filter { $0 != name && $0.contains(name) }
        return MacViewIcons.available(name) ? [name] + matches : matches
    }

    private func choose(_ name: String) {
        icons.set(name, for: view)
        dismiss()
    }

    var body: some View {
        let matches = choices
        let current = icons.icon(for: view)
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("\(view.title) icon").font(.headline)
                Spacer()
                Button("Use Default") { choose(view.defaultIcon) }
                    .disabled(current == view.defaultIcon)
                    .controlSize(.small)
            }
            TextField("Search or enter an SF Symbol name", text: $query)
                .textFieldStyle(.roundedBorder)
                .onSubmit { if let first = matches.first { choose(first) } }
            ScrollView {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 7), spacing: 4) {
                    ForEach(matches, id: \.self) { name in
                        Button { choose(name) } label: {
                            Image(systemName: name)
                                .font(.system(size: 17))
                                .frame(maxWidth: .infinity, minHeight: 36)
                                .background(RoundedRectangle(cornerRadius: 8)
                                    .fill(Color.primary.opacity(name == current ? 0.16 : hovered == name ? 0.08 : 0)))
                                .overlay(RoundedRectangle(cornerRadius: 8)
                                    .strokeBorder(Color.primary.opacity(name == current ? 0.7 : 0)))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .onHover { inside in hovered = inside ? name : nil }
                        .accessibilityLabel(name)
                        .accessibilityAddTraits(name == current ? .isSelected : [])
                    }
                }
            }
            .frame(height: 238)
            .overlay { if matches.isEmpty { Text("No matching symbols").foregroundStyle(.secondary) } }
            Text(hovered ?? current).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1)
        }
        .padding(16)
        .frame(width: 340)
    }
}

/// Settings → Appearance: how the transcript reads, with a live preview.
private struct AppearanceSettingsView: View {
    private let settings = ReaderStyleSettings()
    @AppStorage(Theme.schemeKey) private var themeScheme = "system"
    @AppStorage(Theme.backgroundKey) private var themeBackground = "standard"
    @AppStorage(Theme.highlightKey) private var themeHighlight = "default"
    @AppStorage("readerGroupSteps") private var groupSteps = true
    @AppStorage("sidebarLineSpacing") private var sidebarLineSpacing = 2.0
    @AppStorage("sidebarRowSpacing") private var sidebarRowSpacing = 0.0

    private static let preview = """
    ## A quick preview
    This is how replies read. Adjust **text size**, line height, and spacing until long answers feel comfortable. Code like `git status` gets its own font.

    - Lists wrap with a hanging indent, so longer items stay easy to scan.
    - Tables, quotes, and code blocks follow the same settings.

    | Setting | Effect |
    |---|---|
    | Line height | Space between wrapped lines |
    | Paragraph spacing | Space between blocks |
    """

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    ForEach(["MacBook", "Mac Studio"], id: \.self) { key in
                        LabeledContent {
                            HStack(spacing: 10) {
                                ComputerNicknameField(storageKey: key, fallbackName: key)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(maxWidth: 180)
                                ComputerIconPicker(key, displayName: "")
                                    .labelsHidden()
                                    .fixedSize()
                            }
                        } label: {
                            Text(key)
                        }
                    }
                } header: {
                    Text("Computers")
                } footer: {
                    Text("Give each connected computer a nickname and icon. Leave a nickname blank to use its default name.")
                        .foregroundStyle(.secondary)
                }
                Section {
                    Picker("Theme", selection: $themeScheme) {
                        Text("System").tag("system")
                        Text("Light").tag("light")
                        Text("Dark").tag("dark")
                    }
                    .pickerStyle(.segmented)
                    .disabled(themeBackground != "standard")
                    LabeledContent("Background") {
                        HStack(spacing: 8) {
                            ForEach(Theme.backgrounds, id: \.id) { option in
                                Button { themeBackground = option.id } label: {
                                    VStack(spacing: 3) {
                                        RoundedRectangle(cornerRadius: 5)
                                            .fill(Theme.background(option.id) ?? Color.windowBackground)
                                            .frame(width: 34, height: 22)
                                            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color.primary.opacity(themeBackground == option.id ? 1 : 0.2),
                                                                                                   lineWidth: themeBackground == option.id ? 2 : 1))
                                        Text(option.label).font(.caption2).foregroundStyle(.secondary)
                                    }
                                }
                                .buttonStyle(.plain)
                            }
                            VStack(spacing: 3) {
                                ColorPicker("Custom", selection: Binding(
                                    get: { Theme.background(themeBackground) ?? .black },
                                    set: { themeBackground = ReaderStyle.hex($0) }
                                ), supportsOpacity: false)
                                .labelsHidden()
                                Text("Custom").font(.caption2).foregroundStyle(themeBackground.hasPrefix("#") ? .primary : .secondary)
                            }
                        }
                    }
                    LabeledContent("Highlight") {
                        HStack(spacing: 6) {
                            Button { themeHighlight = "default" } label: {
                                Circle().fill(Color.primary).frame(width: 18, height: 18)
                                    .overlay(Circle().strokeBorder(Color.secondary, lineWidth: themeHighlight == "default" ? 2 : 0).padding(-3))
                            }
                            .buttonStyle(.plain)
                            .help("Plain (white in dark mode, black in light)")
                            ForEach(ReaderStyle.bubbleColors.filter { $0.id != "gray" }, id: \.id) { preset in
                                Button { themeHighlight = preset.id } label: {
                                    Circle().fill(preset.color).frame(width: 18, height: 18)
                                        .overlay(Circle().strokeBorder(Color.primary, lineWidth: themeHighlight == preset.id ? 2 : 0).padding(-3))
                                }
                                .buttonStyle(.plain)
                                .help(preset.label)
                            }
                            ColorPicker("Custom", selection: Binding(
                                get: { Color.highlight },
                                set: { themeHighlight = ReaderStyle.hex($0) }
                            ), supportsOpacity: false)
                            .labelsHidden()
                            .help("Custom color")
                        }
                    }
                } header: {
                    Text("Window")
                } footer: {
                    Text("A dark background keeps Chatterbox in dark mode so text stays readable. The highlight marks selection, unread badges, progress, and main buttons.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section {
                    ViewIconControls()
                } header: {
                    HStack {
                        Text("View icons")
                        Spacer()
                        Button("Reset Icons") { MacViewIcons.shared.reset() }
                            .font(.callout)
                            .buttonStyle(.link)
                            .disabled(!MacViewIcons.shared.isCustomized)
                    }
                }
                Section("Text") {
                    Picker("Font", selection: settings.$design) {
                        ForEach(ReaderStyle.designs, id: \.id) { Text($0.label).tag($0.id) }
                    }
                    slider("Text size", value: settings.$textSize, range: 11...22, step: 1, unit: "pt")
                    slider("Line height", value: settings.$lineSpacing, range: 0...12, step: 1, unit: "pt",
                           hint: "Extra space between wrapped lines")
                    slider("Paragraph spacing", value: settings.$paragraphSpacing, range: 4...28, step: 1, unit: "pt")
                    slider("Code size", value: settings.$codeSize, range: 10...20, step: 1, unit: "pt")
                }
                Section {
                    colorRow("Claude", selection: syncedColor("claude", settings.$claudeColor))
                    colorRow("Codex", selection: syncedColor("codex", settings.$codexColor))
                    colorRow("Gemini", selection: syncedColor("gemini", settings.$geminiColor))
                    colorRow("Bedrock", selection: syncedColor("bedrock", settings.$bedrockColor))
                    colorRow("Queued messages", selection: settings.$queuedColor)
                    slider("Bubble strength", value: Binding(get: { settings.bubbleStrength * 100 }, set: { settings.bubbleStrength = $0 / 100 }),
                           range: 5...60, step: 1, unit: "%")
                } header: {
                    Text("Colors")
                } footer: {
                    Text("Model colors sync across paired devices. The queued message color and bubble strength stay on this Mac.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("Steps and thinking") {
                    Toggle("Group steps into one row", isOn: $groupSteps)
                    Toggle("Compact step rows", isOn: settings.$compactSteps)
                    Text("Tightens the spacing of \u{201C}Running\u{2026}\u{201D} rows, notes, and thinking.")
                        .font(.caption).foregroundStyle(.secondary)
                    Toggle("Show thinking", isOn: settings.$showThinking)
                }
                Section("Layout") {
                    slider("Conversation width", value: settings.$contentWidth, range: 560...1400, step: 20, unit: "pt",
                           hint: "The widest the session column gets in a large window")
                }
                Section("Sidebar") {
                    slider("Space between lines", value: $sidebarLineSpacing, range: 0...10, step: 1, unit: "pt",
                           hint: "Between a project's name, tags, pins and latest line")
                    slider("Space between projects", value: $sidebarRowSpacing, range: 0...24, step: 2, unit: "pt",
                           hint: "Extra room between rows in the sidebar")
                }
                Section {
                    Button("Restore Defaults") {
                        settings.reset()
                        _ = MacModelColors.update(edits: Companion.ModelColors.builtIn)
                        MacViewIcons.shared.reset()
                        sidebarLineSpacing = 2
                        sidebarRowSpacing = 0
                    }
                }
            }
            .formStyle(WideFormStyle())

            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ItemView(item: DisplayItem(kind: .user, text: "Claude, can you make the replies easier to read?"), agent: .claude)
                        .padding(.vertical, settings.style.paragraphSpacing / 2)
                    ItemView(item: DisplayItem(kind: .user, text: "Codex, check the build too."), agent: .codex)
                        .padding(.vertical, settings.style.paragraphSpacing / 2)
                    ItemView(item: DisplayItem(kind: .user, text: "Gemini, sketch a quick layout."), agent: .gemini)
                        .padding(.vertical, settings.style.paragraphSpacing / 2)
                    ItemView(item: DisplayItem(kind: .user, text: "Bedrock, summarize these notes."), agent: .claude)
                        .environment(\.bubbleTint, settings.style.bedrockColor)
                        .padding(.vertical, settings.style.paragraphSpacing / 2)
                    HStack(spacing: 8) {
                        Image(systemName: "clock")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(settings.style.queuedColor)
                        Text("Queued: run the tests after this finishes.")
                            .font(.callout)
                        Spacer(minLength: 8)
                        QueuedCountBadge(count: 2, isRunning: true, accent: settings.style.queuedColor)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(settings.style.queuedColor.opacity(0.08)))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(settings.style.queuedColor.opacity(0.32), style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
                    .padding(.vertical, settings.style.paragraphSpacing / 2)
                    ItemView(item: DisplayItem(kind: .tool, text: "Reading MarkdownText.swift", toolState: .done))
                        .padding(.vertical, settings.compactSteps ? 1 : settings.style.paragraphSpacing / 2)
                    if settings.showThinking {
                        ItemView(item: DisplayItem(kind: .thought, text: "Checking the current spacing"))
                            .padding(.vertical, settings.compactSteps ? 1 : settings.style.paragraphSpacing / 2)
                    }
                    MarkdownText(text: Self.preview)
                        .padding(.vertical, settings.style.paragraphSpacing / 2)
                }
                .environment(\.readerStyle, settings.style)
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 300)
            .background(Color(nsColor: .textBackgroundColor))
            .overlay(alignment: .top) { Divider() }
        }
        .frame(maxWidth: .infinity)
    }

    private func syncedColor(_ provider: String, _ selection: Binding<String>) -> Binding<String> {
        Binding(get: { selection.wrappedValue }, set: { value in
            selection.wrappedValue = value
            _ = MacModelColors.update(edits: [provider: value])
        })
    }

    private func colorRow(_ title: String, selection: Binding<String>) -> some View {
        LabeledContent(title) {
            HStack(spacing: 6) {
                ForEach(ReaderStyle.bubbleColors, id: \.id) { preset in
                    Button { selection.wrappedValue = preset.id } label: {
                        Circle().fill(preset.color).frame(width: 18, height: 18)
                            .overlay(Circle().strokeBorder(Color.primary, lineWidth: selection.wrappedValue == preset.id ? 2 : 0))
                    }
                    .buttonStyle(.plain)
                    .help(preset.label)
                }
                ColorPicker("Custom", selection: Binding(
                    get: { ReaderStyle.bubbleColor(selection.wrappedValue) },
                    set: { selection.wrappedValue = ReaderStyle.hex($0) }
                ), supportsOpacity: false)
                .labelsHidden()
                .help("Custom color")
            }
        }
    }

    private func slider(_ title: String, value: Binding<Double>, range: ClosedRange<Double>, step: Double,
                        unit: String, hint: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            LabeledContent(title) {
                HStack {
                    Slider(value: value, in: range, step: step).frame(width: 200)
                    Text("\(Int(value.wrappedValue)) \(unit)")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(width: 52, alignment: .trailing)
                }
            }
            if let hint { Text(hint).font(.caption).foregroundStyle(.secondary) }
        }
    }
}

/// Settings → Instructions: what Chatterbox tells both agents (its own block, each Studio's
/// note, a session's Brief, the project file handed across), your own instructions for every
/// chat, and each agent's own global file. Read-only previews come from the same Prompts
/// functions a launch uses.
struct InstructionsSettingsView: View {
    private struct ProjectFileInfo: Identifiable, Sendable {
        let name: String
        let folder: String
        let claude: String
        let codex: String
        let summary: String
        var id: String { folder }
    }

    @AppStorage("defaultPersonality") private var personality = Personality.friendly
    @Environment(AppModel.self) private var model
    /// Each project's handed-across file, per agent, with precomputed summary loaded off-main.
    @State private var projectFiles: [ProjectFileInfo] = []

    var body: some View {
        Form {
            Section {
                ScrollView {
                    Text(Prompts.agentInstructions(personality))
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: 170)
            } header: {
                Text("Chatterbox instructions")
            } footer: {
                Text("Added to Claude Code's and Codex's own system prompts in every session: your tone (shown for the default tone), plus notes about the session window. Each agent keeps its own base prompt.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section {
                DisclosureGroup("A session's Brief") { preview(Prompts.briefBlock("(The session's Brief, as set in its toolbar.)")) }
            } header: {
                Text("Also sent, when it applies")
            } footer: {
                Text("After the block above, in this order: any matching Hub, Space, or Playbook pointers, the session's Brief (when it has one), your instructions below, then the project file meant for the other agent.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section {
                if projectFiles.isEmpty {
                    Text("No projects yet.").font(.caption).foregroundStyle(.secondary)
                }
                ForEach(projectFiles) { project in
                    DisclosureGroup {
                        if !project.claude.isEmpty { Text("Claude gets").font(.caption.weight(.medium)); preview(project.claude) }
                        if !project.codex.isEmpty { Text("Codex gets").font(.caption.weight(.medium)); preview(project.codex) }
                    } label: {
                        LabeledContent(project.name) {
                            Text(project.summary).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .disabled(project.claude.isEmpty && project.codex.isEmpty)
                }
            } header: {
                Text("Project files handed across")
            } footer: {
                Text("Claude gets the project's AGENTS.md and Codex gets its CLAUDE.md, so one file reaches both. Skipped when CLAUDE.md already imports AGENTS.md (an @AGENTS.md line), since Claude reads it then.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .task(id: model.sidebarProjects.compactMap(\.record.projectFolder)) { await loadProjectFiles() }

            UserInstructionsEditorSection()

            Section {
                fileRow("Claude Code: ~/.claude/CLAUDE.md", "\(NSHomeDirectory())/.claude/CLAUDE.md")
                fileRow("Codex: ~/.codex/AGENTS.md", "\(NSHomeDirectory())/.codex/AGENTS.md")
            } header: {
                Text("Each agent's own global instructions")
            } footer: {
                Text("In a project, Claude reads CLAUDE.md and Codex reads AGENTS.md; Chatterbox hands each agent the other's (see above). Edit them from the project's folder menu in the toolbar.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(WideFormStyle())
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func fileRow(_ title: String, _ path: String) -> some View {
        LabeledContent(title) {
            Button(FileManager.default.fileExists(atPath: path) ? "Edit" : "Create") { openForEditing(path) }
        }
    }

    private func preview(_ text: String) -> some View {
        ScrollView {
            Text(text)
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(height: 140)
    }

    /// What each agent gets from the project, in a few words.
    nonisolated private static func handedAcross(_ folder: String, claude: String, codex: String) -> String {
        func has(_ name: String) -> Bool {
            ((try? String(contentsOfFile: folder + "/" + name, encoding: .utf8)) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        }
        // A file that's there but not sent was skipped for an @ import.
        let parts = [
            !claude.isEmpty ? "Claude gets AGENTS.md" : has("AGENTS.md") ? "AGENTS.md not sent (@ import)" : nil,
            !codex.isEmpty ? "Codex gets CLAUDE.md" : has("CLAUDE.md") ? "CLAUDE.md not sent (@ import)" : nil,
        ].compactMap { $0 }
        return parts.isEmpty ? "No CLAUDE.md or AGENTS.md" : parts.joined(separator: " \u{00B7} ")
    }

    /// Each project's file for the other agent, loaded off the main thread.
    private func loadProjectFiles() async {
        var seen = Set<String>()
        let inputs: [(name: String, folder: String)] = model.sidebarProjects.compactMap { session in
            guard let folder = session.record.projectFolder, seen.insert(folder).inserted else { return nil }
            return (session.projectName, folder)
        }
        let loaded = await Task.detached(priority: .userInitiated) {
            inputs.map { item -> ProjectFileInfo in
                let claude = Prompts.crossAgentProjectFile(for: .claude, folder: item.folder)
                let codex = Prompts.crossAgentProjectFile(for: .codex, folder: item.folder)
                let summary = Self.handedAcross(item.folder, claude: claude, codex: codex)
                return ProjectFileInfo(name: item.name, folder: item.folder, claude: claude, codex: codex, summary: summary)
            }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }.value
        guard !Task.isCancelled else { return }
        projectFiles = loaded
    }
}

/// Isolated so typing in user instructions doesn't re-evaluate the rest of `InstructionsSettingsView`.
private struct UserInstructionsEditorSection: View {
    @State private var draft = Prompts.userInstructions
    @State private var saved = Prompts.userInstructions

    var body: some View {
        Section {
            TextEditor(text: $draft)
                .font(.system(.callout, design: .monospaced))
                .frame(height: 170)
            HStack {
                Button("Save") { save() }.disabled(draft == saved)
                Button("Revert") { draft = saved }.disabled(draft == saved)
                Spacer()
                Button("Show File") { reveal(Prompts.userInstructionsFile) }
            }
        } header: {
            Text("Your instructions for every session")
        } footer: {
            Text("Sent to both agents. New sessions get them in their instructions; ongoing sessions get the update with your next message. Stored in \((Prompts.userInstructionsFile.path as NSString).abbreviatingWithTildeInPath).")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func save() {
        let url = Prompts.userInstructionsFile
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? draft.write(to: url, atomically: true, encoding: .utf8)
        saved = draft
    }

    private func reveal(_ url: URL) {
        if !FileManager.default.fileExists(atPath: url.path) { save() }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
}

/// Opens a Markdown file in the user's editor, creating it first if needed.
@MainActor
func openForEditing(_ path: String) {
    let url = URL(fileURLWithPath: path)
    if !FileManager.default.fileExists(atPath: path) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? "".write(to: url, atomically: true, encoding: .utf8)
    }
    let textEdit = URL(fileURLWithPath: "/System/Applications/TextEdit.app")
    if NSWorkspace.shared.urlForApplication(toOpen: url) != nil {
        NSWorkspace.shared.open(url)
    } else {
        NSWorkspace.shared.open([url], withApplicationAt: textEdit, configuration: NSWorkspace.OpenConfiguration())
    }
}

/// Uses the shared idle-safe job; status survives closing Settings or reopening the app.
struct BackgroundServiceSection: View {
    var restart = BackgroundServiceRestart.shared
    /// The service shuts down booted iOS simulators nothing has used for 30 minutes (SimulatorSweeper).
    @AppStorage("idleSimulatorShutdown") private var idleSimulatorShutdown = true
    /// Open models on Shelby-PC offered in model pickers (PCModels.enabled); off while the PC is down.
    @AppStorage("openModelsEnabled") private var openModelsEnabled = true
    /// Desk tasks scored "can run without you" start by themselves (plans/desk-confidence.md).
    @AppStorage("deskAutoStart") private var deskAutoStart = true
    @AppStorage("deskAlwaysOn") private var deskAlwaysOn = false
    @AppStorage("deskDigestHour") private var deskDigestHour = 8
    @AppStorage("deskDigestMinute") private var deskDigestMinute = 30
    /// The Mac's pressure (PressureMonitor): when it's busy or overloaded, and whether work
    /// threads wait. Defaults as MacPressure.Thresholds.
    @AppStorage("pressureHoldsWork") private var pressureHoldsWork = true
    @AppStorage("pressure.criticalCPUPercent") private var criticalCPU = 95.0
    @AppStorage("pressure.criticalMemoryPercent") private var criticalMemory = 95.0
    @AppStorage("pressure.stepDownMinutes") private var stepDownMinutes = 3.0

    var body: some View {
        Section {
            if Flavor.studioConfigured {
                LabeledContent("Host") {
                    Button("Connect to Mac Studio") { StudioClient.shared.enter() }
                        .accessibilityIdentifier("studio-connect")
                }
            }
            LabeledContent("Connection") {
                Text(RuntimeClient.shared.connected ? "Connected" : "Reconnecting…")
                    .foregroundStyle(.secondary)
            }
            HStack {
                Text("Restart the background service")
                Spacer()
                Button("Restart Background Service") { Task { await restart.restart() } }
                    .disabled(restart.pending)
                    .help("Restart the service between turns, as soon as no reply is mid-stream (replies carry on in their hosts), and reconnect")
                    .accessibilityIdentifier("restart-background-service")
            }
            Toggle("Shut down idle iOS simulators", isOn: $idleSimulatorShutdown)
                .help("Every 10 minutes, shut down booted simulators that no build, test or Simulator window has used for 30 minutes. Devices are never deleted.")
                .accessibilityIdentifier("idle-simulator-shutdown")
            Text("Booted simulators no build, test or Simulator window has used for 30 minutes are shut down (never deleted) to free their memory. Logged in chatterboxd.log.")
                .font(.caption).foregroundStyle(.secondary)
            if !PCModels.hiddenForNow {
                Toggle("Offer open models on \(RemoteMachine.pc.name)", isOn: $openModelsEnabled)
                    .help("Show the Open models choice in model pickers on the Mac and the phone. Turn it off while the PC is down; chats already on an open model keep theirs.")
                    .accessibilityIdentifier("open-models-enabled")
            }
            Toggle("Always-on Desk: watch ClickUp and USA Archery mail", isOn: $deskAlwaysOn)
                .help("Checks ClickUp every 3 minutes and USA Archery mail (through Apple Mail) every minute. Each change wakes a short Desk run that updates the board; urgent things notify your phone, the rest come in a morning digest. Nothing is sent or changed in ClickUp or Outlook.")
                .accessibilityIdentifier("desk-always-on")
            if deskAlwaysOn {
                DatePicker("Morning digest (weekdays)", selection: Binding(get: {
                    Calendar.current.date(bySettingHour: deskDigestHour, minute: deskDigestMinute, second: 0, of: Date()) ?? Date()
                }, set: { date in
                    deskDigestHour = Calendar.current.component(.hour, from: date)
                    deskDigestMinute = Calendar.current.component(.minute, from: date)
                }), displayedComponents: .hourAndMinute)
                .accessibilityIdentifier("desk-digest-time")
            }
            Toggle("Start Desk tasks that can run without you", isOn: $deskAutoStart)
                .help("Tasks brought onto the Desk are scored Yes or No: can an agent finish this without you? Yes tasks with a place start by themselves, two at a time, and their cards say Started automatically. Off: the scores still show, nothing starts.")
                .accessibilityIdentifier("desk-auto-start")
            LabeledContent("Mac load") { MacPressureBadge(alwaysLabelled: true) }
            Toggle("Hold back work threads when the Mac is under pressure", isOn: $pressureHoldsWork)
                .help("While the Mac is busy, new work threads wait to start until it's OK; while it's overloaded, work threads don't start their next turn either. A reply already going is never stopped.")
                .accessibilityIdentifier("pressure-holds-work")
            Stepper(value: $criticalCPU, in: 50...100, step: 1) {
                LabeledContent("Overloaded when CPU is over", value: "\(Int(criticalCPU))% in use, for 2 min")
            }
            Stepper(value: $criticalMemory, in: 50...100, step: 1) {
                LabeledContent("Or memory is over", value: "\(Int(criticalMemory))% used, for 2 min")
            }
            Stepper(value: $stepDownMinutes, in: 1...30, step: 1) {
                LabeledContent("Calmer level after", value: "\(Int(stepDownMinutes)) min calm")
            }
            Text("Every 10 seconds the service reads how much of the CPU and memory is in use. Only when either stays over its line for 2 minutes is the Mac Overloaded: new builds wait, unused simulators are shut down, and work threads don't start their next turn. Load, swap and temperature are shown but don't decide. Never a running build or reply is stopped. Level changes are logged in chatterboxd.log.")
                .font(.caption).foregroundStyle(.secondary)
            if !restart.message.isEmpty {
                HStack(alignment: .top, spacing: 12) {
                    Text(restart.message)
                        .font(.callout)
                        .foregroundStyle(restart.phase == .failed ? Color.red : Color.secondary)
                        .accessibilityIdentifier("background-service-restart-status")
                    Spacer()
                    if FileManager.default.fileExists(atPath: restart.reportURL.path) {
                        Button("Show Restart Report") { NSWorkspace.shared.activateFileViewerSelecting([restart.reportURL]) }
                    }
                }
            }
        } header: { Text("Background service") }
        footer: {
            Text("Restarts between turns: as soon as no reply is mid-stream for a few seconds, 20 minutes at the latest. Replies carry on in their hosts; Chatterbox reconnects automatically, and chats and drafts are kept.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .task {
            repeat {
                restart.refresh()
                try? await Task.sleep(for: .seconds(2))
            } while !Task.isCancelled
        }
    }
}

/// Hang and crash reports: what Chatterbox recorded when it stopped responding or didn't
/// quit cleanly.
private struct DiagnosticsSection: View {
    private let diagnostics = Diagnostics.shared

    var body: some View {
        Section {
            if diagnostics.reports.isEmpty {
                Text("No reports. If Chatterbox stops responding for more than 2 seconds, or doesn't close properly, a report shows up here. If the window looks stuck, press ⌃⌥⌘D (Help → Report a Freeze) to capture one on the spot.")
                    .foregroundStyle(.secondary)
            }
            ForEach(diagnostics.reports.prefix(8)) { report in
                HStack {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(report.title)
                        Text(report.date.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString((try? String(contentsOf: report.url, encoding: .utf8)) ?? "", forType: .string)
                    }
                    .help("Copy the whole report, to paste into a session")
                    Button("Show") { NSWorkspace.shared.activateFileViewerSelecting([report.url]) }
                }
            }
            HStack {
                Spacer()
                Button("Open Reports Folder") { NSWorkspace.shared.open(Diagnostics.folder) }
            }
        } header: {
            Text("Diagnostics")
        } footer: {
            Text("Reports are plain text in \(Diagnostics.folder.path.replacingOccurrences(of: NSHomeDirectory(), with: "~")). Paste one into a session, or ask an agent to read the newest, to find what froze.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .onAppear { diagnostics.reload() }
    }
}


/// Dedicated Settings tab; the existing editor, storage and scope controls are reused.
struct SecretsSettingsView: View {
    var body: some View {
        Form { SecretsSection() }
            .formStyle(WideFormStyle())
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Secrets & accounts for agents: kept in Keychain, given to chats as environment variables.
struct SecretsSection: View {
    @Environment(AppModel.self) private var model
    private let vault = SecretVault.shared
    @State private var editing: SecretEntry?
    @State private var removing: SecretEntry?
    @State private var serviceAvailability: [String: Bool]?
    @State private var serviceStatus: String?
    @State private var authorizing: UUID?

    var body: some View {
        Section {
            if vault.entries.isEmpty {
                Text("No secrets yet. Add an API key, a token, or an account's password, and agents can use it in commands without ever seeing it.")
                    .foregroundStyle(.secondary)
            }
            ForEach(vault.entries) { entry in
                let hasAnyValue = vault.hasValue(entry) || serviceAvailability?[entry.id.uuidString] == true
                HStack(spacing: 10) {
                    Image(systemName: entry.isAccount ? "person.badge.key" : "key")
                        .foregroundStyle(hasAnyValue ? Color.secondary : Color.orange)
                        .frame(width: 18)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(entry.name)
                        Text("$\(entry.variable)\(entry.isAccount ? " \u{00B7} \(entry.username)" : "") \u{00B7} \(scope(entry))")
                            .font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer()
                    if !hasAnyValue { Text("No value").font(.caption).foregroundStyle(.orange) }
                    if RuntimeClient.usesDaemon, let available = serviceAvailability?[entry.id.uuidString] {
                        if available {
                            Text("Available to sessions").font(.caption).foregroundStyle(.secondary)
                        } else {
                            Button(authorizing == entry.id ? "Waiting for Keychain…" : "Allow Background Access") {
                                authorize(entry)
                            }
                            .disabled(authorizing != nil)
                            .help("Let macOS ask whether chatterboxd may read \(entry.name) from Keychain")
                        }
                    }
                    Button("Edit") { editing = entry }
                    Button(role: .destructive) { removing = entry } label: { Image(systemName: "trash") }
                        .buttonStyle(.borderless).help("Remove \(entry.name)").accessibilityLabel("Remove \(entry.name)")
                }
            }
            HStack {
                Spacer()
                Button("Add Secret\u{2026}") { editing = SecretEntry(name: "", variable: "") }
            }
            if let serviceStatus {
                Text(serviceStatus).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
        } header: {
            Text("Secrets & Accounts")
        } footer: {
            Text("Values are kept in your Mac's Keychain and never shown here again. Sessions in scope get each one as an environment variable for the commands their agent runs; the agent is told only its name and what it's for, and any value that shows up in a session is masked. A command that prints a value would still show it to the agent's model, so agents are told never to.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .task { await refreshServiceSecrets() }
        .onChange(of: RuntimeClient.shared.connected) { _, connected in
            if connected { Task { await refreshServiceSecrets() } }
        }
        .sheet(item: $editing) { entry in
            SecretEditor(entry: entry, isNew: !vault.entries.contains { $0.id == entry.id },
                         tags: ContextTags.load().activeTags,
                         hubs: model.activeHubs.map { (name: $0.name, id: $0.id) },
                         projects: model.sidebarProjects.compactMap { session in
                             session.record.projectFolder.map { (name: session.projectName, folder: $0) }
                         },
                         studios: model.studios.map { (name: $0.name, id: $0.id) }) { saved, value in
                try vault.save(saved, value: value)
                // A new key (or a new value) lives in Keychain under this app's access only: ask
                // for the background service's access now, while you're here, not when a
                // session finds it missing. Not for a test vault (no Keychain), or with no value.
                if RuntimeClient.usesDaemon, !(value ?? "").isEmpty, serviceAvailability?[saved.id.uuidString] != true {
                    authorize(saved)
                } else {
                    restartClaudeChats()
                }
            }
        }
        .alert("Remove \(removing?.name ?? "")?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } })) {
            Button("Remove", role: .destructive) {
                if let entry = removing { vault.remove(entry); restartClaudeChats() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Deletes it from Keychain. Sessions lose $\(removing?.variable ?? "") with their next message.")
        }
    }

    private func scope(_ entry: SecretEntry) -> String {
        if entry.isEverywhere { return "all sessions" }
        let registry = ContextTags.load()
        let tags = entry.tags.map { slug in
            let norm = ContextTag.normalizeSlug(slug)
            return (registry.tag(for: norm)?.name ?? norm) + " Playbook"
        }
        let hubs = entry.hubs.map { id in model.hub(id).map { "\($0.name) Hub" } ?? "a removed Hub" }
        let projects = entry.projects.map { folder in model.session(boundTo: folder)?.projectName ?? URL(fileURLWithPath: folder).lastPathComponent }
        let studios = entry.studios.map { id in model.studios.first { $0.id == id }.map { "\($0.name) Studio" } ?? "a removed Studio" }
        return (tags + hubs + projects + studios).joined(separator: ", ")
    }

    /// Claude Code reads its environment at launch: idle chats restart into the new one.
    private func restartClaudeChats() {
        if RuntimeClient.usesDaemon {
            Task { await refreshServiceSecrets() }
        } else {
            for session in model.sessions where session.record.backend == .claude { session.restartClaudeForNewTools() }
        }
    }

    /// Status contains only entry IDs and booleans. Secret values never cross this socket.
    private func refreshServiceSecrets() async {
        try? vault.reload()
        guard RuntimeClient.usesDaemon, authorizing == nil else { return }
        do {
            let reply = try await RuntimeClient.shared.request("refreshSecrets")
            serviceAvailability = reply["availability"]?.object?.compactMapValues(\.bool)
            serviceStatus = nil
        } catch {
            serviceAvailability = nil
            serviceStatus = "Couldn't check background access. If the service is awaiting an update, restart it, then reopen Secrets."
        }
    }

    private func authorize(_ entry: SecretEntry) {
        authorizing = entry.id
        serviceStatus = "macOS may ask you to allow “chatterboxd” to read this saved key. Choose Always Allow to keep access after a service restart."
        Task {
            defer { authorizing = nil }
            do {
                let reply = try await RuntimeClient.shared.request("authorizeSecret", body: ["secretID": .string(entry.id.uuidString)], timeout: .seconds(180))
                serviceAvailability = reply["availability"]?.object?.compactMapValues(\.bool)
                serviceStatus = reply["authorized"]?.bool == true
                    ? "Background access verified. Sessions in scope receive this key with their next message."
                    : "Background access wasn't granted. Try again and approve the macOS Keychain prompt."
            } catch {
                serviceStatus = "Couldn't authorize background access. Check the service connection, then try again."
            }
        }
    }
}

struct SecretEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State var entry: SecretEntry
    let isNew: Bool
    var tags: [ContextTag] = []
    var hubs: [(name: String, id: UUID)] = []
    let projects: [(name: String, folder: String)]
    let studios: [(name: String, id: UUID)]
    let onSave: (SecretEntry, String?) throws -> Void
    @State private var value = ""
    @State private var isAccount = false
    @State private var everywhere = true
    @State private var error: String?
    @State private var variableEdited = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Form {
                Section {
                    Picker("Kind", selection: $isAccount) {
                        Text("API key or token").tag(false)
                        Text("Account").tag(true)
                    }
                    .pickerStyle(.segmented)
                    TextField("Name", text: $entry.name, prompt: Text(isAccount ? "SDHQ WordPress admin" : "Stripe test key"))
                        .onChange(of: entry.name) { _, name in
                            if !variableEdited { entry.variable = SecretEntry.variableName(from: name) }
                        }
                    TextField("Variable", text: Binding(get: { entry.variable }, set: { entry.variable = $0.uppercased(); variableEdited = true }))
                    if isAccount {
                        TextField("User name", text: $entry.username)
                    }
                    SecureField(isAccount ? "Password" : "Value", text: $value,
                                prompt: Text(isNew ? "Paste it here" : "Leave empty to keep the saved one"))
                    TextField("What it's for", text: $entry.note, prompt: Text("Told to agents, e.g. \u{201C}Stripe test mode for the PlayCase store\u{201D}"), axis: .vertical)
                        .lineLimit(1...3)
                } footer: {
                    Text(isAccount
                         ? "Agents get $\(entry.variable.isEmpty ? "NAME" : entry.variable) (the password) and $\(entry.variable.isEmpty ? "NAME" : entry.variable)_USER."
                         : "Agents get it as $\(entry.variable.isEmpty ? "NAME" : entry.variable).")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("Available to") {
                    Toggle("All sessions", isOn: $everywhere)
                    if !everywhere {
                        // Pick any mix; Context Tags, Projects, or Studios.
                        if !tags.isEmpty {
                            Text("Playbooks").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            ForEach(tags) { tag in
                                Toggle(tag.name, isOn: Binding(
                                    get: { entry.tags.contains { ContextTag.normalizeSlug($0) == tag.id } },
                                    set: { on in
                                        if on {
                                            if !entry.tags.contains(tag.id) { entry.tags.append(tag.id) }
                                        } else {
                                            entry.tags.removeAll { ContextTag.normalizeSlug($0) == tag.id }
                                        }
                                    }))
                            }
                        }
                        if !hubs.isEmpty {
                            Text("Hubs").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            ForEach(hubs, id: \.id) { hub in
                                Toggle(hub.name, isOn: Binding(
                                    get: { entry.hubs.contains(hub.id) },
                                    set: { on in
                                        if on {
                                            if !entry.hubs.contains(hub.id) { entry.hubs.append(hub.id) }
                                        } else {
                                            entry.hubs.removeAll { $0 == hub.id }
                                        }
                                    }))
                            }
                        }
                        Text("Projects").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        ForEach(projects, id: \.folder) { project in
                            Toggle(project.name, isOn: Binding(
                                get: { entry.projects.contains(project.folder) },
                                set: { on in
                                    if on { entry.projects.append(project.folder) } else { entry.projects.removeAll { $0 == project.folder } }
                                }))
                        }
                        if projects.isEmpty { Text("No projects yet.").foregroundStyle(.secondary) }
                    }
                }
                if let error {
                    Text(error).foregroundStyle(.orange)
                }
            }
            .formStyle(WideFormStyle())
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(isNew ? "Add" : "Save") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(entry.name.trimmingCharacters(in: .whitespaces).isEmpty || !SecretEntry.isValidVariable(entry.variable)
                              || (isNew && value.isEmpty) || (!everywhere && entry.isEverywhere))
            }
            .padding(16)
        }
        .frame(width: 480, height: 560)
        .onAppear {
            isAccount = entry.isAccount
            everywhere = entry.isEverywhere
            variableEdited = !isNew
        }
    }

    private func save() {
        var saved = entry
        saved.name = saved.name.trimmingCharacters(in: .whitespaces)
        if !isAccount { saved.username = "" }
        if everywhere { saved.projects = []; saved.studios = []; saved.tags = []; saved.hubs = [] }
        do {
            try onSave(saved, value.isEmpty ? nil : value)
            value = ""
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}
