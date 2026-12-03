import SwiftUI

/// The model button (under the message box and in the toolbar) and its popover: your
/// Claude, Codex or the PC's open models, that provider's list, and effort as a slider.
struct ModelPicker: View {
    let session: ChatSession
    /// Toolbar style: an icon and "Model". Otherwise the full summary with the agent's color.
    var compact = false
    /// Composer: the effort slider and the current model, which opens the picker.
    var selectionPill = false
    let summary: String
    let color: Color
    var details: String? = nil
    /// Bumped by Chat → Choose Model (⌘⇧M) to toggle the popover.
    var openRequest = 0
    var handlesKeyboardRequest: () -> Bool = { true }
    @State private var isOpen = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if selectionPill {
                HStack(spacing: 6) {
                    // Drag for effort here, or click the model for the list. Open models and
                    // non-Claude Bedrock models have no effort setting.
                    if !isOpen, session.record.openModel == nil, !session.usesBedrockBridge { ComposerEffortSlider(session: session, color: color).transition(.opacity) }
                    Button { isOpen.toggle() } label: {
                        HStack(spacing: 5) {
                            // An open model runs on the PC; a Bedrock model runs on AWS.
                            if session.record.bedrockModel != nil {
                                Image(systemName: "cloud.fill").font(.system(size: 11)).foregroundStyle(color)
                            } else if session.record.openModel != nil {
                                Image(systemName: "desktopcomputer").font(.system(size: 11)).foregroundStyle(color)
                            } else {
                                Image(session.record.provider.iconName).resizable().scaledToFit().frame(width: 12, height: 12)
                                    .foregroundStyle(color)
                            }
                            Text(summary).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                            Image(systemName: "chevron.up").font(.system(size: 8, weight: .semibold)).foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 9).padding(.vertical, 4)
                        .background(Capsule().fill(color.opacity(0.15)))
                        .overlay(Capsule().strokeBorder(color.opacity(0.65), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .help((details ?? summary) + ". Click to change (\u{2318}\u{21E7}M).")
                    .accessibilityLabel("Model: \(summary)")
                }
                .animation(.easeOut(duration: reduceMotion ? 0.12 : 0.2), value: isOpen)
            } else {
                Button { isOpen.toggle() } label: {
                    if compact {
                        Label("Model", systemImage: "cpu")
                    } else {
                        HStack(spacing: 6) {
                            Circle().fill(color).frame(width: 8, height: 8)
                            Text(summary).lineLimit(1).truncationMode(.tail)
                            Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold))
                        }.foregroundStyle(.secondary).contentShape(Rectangle())
                    }
                }
                .buttonStyle(compact ? AnyButtonStyle(.automatic) : AnyButtonStyle(.plain))
                .help(summary + ". Click to change (\u{2318}\u{21E7}M).")
            }
        }
        .onChange(of: openRequest) {
            if isOpen || handlesKeyboardRequest() { isOpen.toggle() }
        }
        .popover(isPresented: $isOpen, arrowEdge: compact ? .bottom : .top) {
            ModelPopover(session: session) { isOpen = false }
        }
        .task { await ClaudeModels.shared.refresh() }
        .task { if CodexAppServer.shared.models.isEmpty { try? await CodexAppServer.shared.refreshModels() } }
    }
}

/// Lets `ModelPicker` switch between plain (status line) and default (toolbar) button styles.
private struct AnyButtonStyle: PrimitiveButtonStyle {
    private let make: (Configuration) -> AnyView
    init<S: PrimitiveButtonStyle>(_ style: S) { make = { AnyView(style.makeBody(configuration: $0)) } }
    func makeBody(configuration: Configuration) -> some View { make(configuration) }
}

/// Pick a provider, then a model. Drag the effort below.
/// Nothing changes until the next message, so there's no confirm: click away, Esc or Return.
struct ModelPopover: View {
    let session: ChatSession
    let close: () -> Void
    /// Which list shows: Claude's, Codex's, or the open models on the PC. Starts on the current one.
    @State private var provider: ModelProvider
    @State private var showHidden = false
    @FocusState private var focused: Bool

    enum ModelProvider: String, CaseIterable { case claude, codex, gemini, bedrock, open }

    init(session: ChatSession, close: @escaping () -> Void) {
        self.session = session
        self.close = close
        _provider = State(initialValue: session.record.bedrockModel != nil ? .bedrock
                          : session.record.openModel != nil ? .open
                          : ModelProvider(rawValue: session.record.backend.rawValue) ?? .claude)
    }

    /// One size whatever the lists: NSPopover resizing after it's on screen can leave the
    /// content shifted past its edge. The model list takes up the slack.
    static let size = CGSize(width: 380, height: 600)

    private var catalog: ClaudeModels { .shared }
    private var selection: ModelSelection { .shared }
    private var codexModels: [CodexModelInfo] { CodexAppServer.shared.models }
    private var active: Backend { session.record.backend }
    private var current: ModelChoice { ModelSelection.current(session) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if session.isRunning {
                Label("Switching agents waits until the current reply finishes.", systemImage: "hourglass")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    // Pick the provider, then its models.
                    Picker("Provider", selection: $provider) {
                        Text("Claude").tag(ModelProvider.claude)
                        Text("Codex").tag(ModelProvider.codex)
                        Text("Gemini").tag(ModelProvider.gemini)
                        if BedrockModels.enabled || session.record.bedrockModel != nil { Text("Bedrock").tag(ModelProvider.bedrock) }
                        if PCModels.enabled { Text("Open models").tag(ModelProvider.open) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .padding(.horizontal, 8).padding(.bottom, 4)
                    switch provider {
                    case .claude: claudeRows
                    case .codex: codexRows
                    case .gemini: geminiRows
                    case .bedrock: bedrockRows
                    case .open: openModelRows
                    }
                }
            }
            .frame(minHeight: 160, maxHeight: .infinity)

            Divider()
            runOnSection
            if session.record.openModel != nil {
                Text("Open models run on \(RemoteMachine.pc.name)'s graphics card at medium effort.")
                    .font(.callout).foregroundStyle(.secondary)
            } else if session.usesBedrockBridge {
                Text("Runs on Amazon Bedrock (\(BedrockModels.region)) via Converse API.")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                effortSection
            }
            if session.supportsFastMode, session.record.openModel == nil, session.record.bedrockModel == nil {
                Toggle("Fast mode", isOn: Binding(get: { session.fastMode }, set: { session.setFastMode($0) }))
                    .toggleStyle(.switch)
                Text(session.fastModeNote)
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if active == .codex, session.record.openModel == nil, session.record.bedrockModel == nil,
               EasyCLIProxy.shared.isEnabled || session.codexRoute != nil { connectionSection }
            Divider()
            HStack {
                Text("Applies from your next message.").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Refresh Lists") {
                    Task {
                        await catalog.refresh(force: true)
                        try? await CodexAppServer.shared.refreshModels()
                        await BedrockModels.shared.refresh(force: true)
                    }
                }
                .buttonStyle(.link).font(.caption)
            }
        }
        .padding(14)
        .frame(width: Self.size.width, height: Self.size.height, alignment: .top)
        // Return closes, as Esc does.
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onAppear { focused = true }
        .onKeyPress(.return) { close(); return .handled }
        .task { await PCModels.shared.refresh() }
        .task { await BedrockModels.shared.refresh() }
    }

    private func heading(_ title: String) -> some View {
        Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            .padding(.horizontal, 8).padding(.top, 2).padding(.bottom, 2)
    }

    /// A model from the other agent can't be picked while a reply runs.
    private func locked(_ choice: ModelChoice) -> Bool { session.isRunning && choice.backend != active }

    private func pick(_ choice: ModelChoice) {
        guard !locked(choice) else { return }
        if session.record.openModel != nil { session.setOpenModel(nil) }
        if session.record.bedrockModel != nil { session.setBedrockModel(nil) }
        selection.choose(choice, for: session)
    }

    // MARK: - Models

    private var claudeCurrent: ClaudeCodeModel { catalog.info(session.record.model) }

    @ViewBuilder
    private var claudeRows: some View {
        let current = claudeCurrent
        let models = catalog.models.contains { $0.value == current.value } ? catalog.models : [current] + catalog.models
        ForEach(models) { m in
            row(ModelChoice(backend: .claude, model: m.value), detail: m.detail)
        }
    }

    @ViewBuilder
    private var codexRows: some View {
        let chosen = active == .codex ? session.record.codex?.model : nil
        let fallback = codexModels.first(where: \.isDefault)?.displayName
        row(ModelChoice(backend: .codex, model: nil), detail: fallback.map { "Currently \($0)" })
        let entries = CodexModelCatalog.entries(codexModels, chosen: chosen)
        let shown = entries.filter { $0.isCurrent || $0.model.model == chosen }
        ForEach(shown.filter { !$0.isClaude }) { entry in
            row(ModelChoice(backend: .codex, model: entry.model.model), detail: nil)
        }
        let proxied = shown.filter(\.isClaude)
        if !proxied.isEmpty {
            heading("Claude via proxy").padding(.top, 4)
            ForEach(proxied) { entry in row(ModelChoice(backend: .codex, model: entry.model.model), detail: nil) }
        }
        let more = CodexModelCatalog.entries(codexModels.map { var m = $0; m.hidden = false; return m })
            .filter { entry in !shown.contains { $0.id == entry.id } && !entry.model.model.hasPrefix("gpt-image") }
        if !more.isEmpty {
            DisclosureGroup("More Codex models", isExpanded: $showHidden) {
                ForEach(more) { entry in
                    row(ModelChoice(backend: .codex, model: entry.model.model), detail: entry.isClaude ? "Claude, through the proxy" : nil)
                }
            }
            .font(.callout).padding(.horizontal, 8).padding(.top, 4)
        }
    }

    @ViewBuilder
    private var geminiRows: some View {
        if GeminiACPProcess.locateBinary() == nil {
            Text("Install Antigravity CLI (`agy`) to use Gemini: antigravity.google/cli")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 8).padding(.bottom, 2)
        }
        ForEach(GeminiModels.shared.models) { m in
            row(ModelChoice(backend: .gemini, model: m.id), detail: m.id == GeminiModels.shared.defaultModel ? "agy's default" : nil)
        }
    }

    /// A model: click to pick it.
    private func row(_ choice: ModelChoice, detail: String?) -> some View {
        let selected = choice == current && session.record.openModel == nil && session.record.bedrockModel == nil
        let other = choice.backend != active
        let note = other ? "switches to \(choice.backend.label)" : detail
        return HStack(spacing: 6) {
            Button { pick(choice) } label: {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "checkmark").font(.caption.weight(.bold))
                        .foregroundStyle(Color.highlight).opacity(selected ? 1 : 0)
                    Image(choice.backend == .gemini ? Backend.gemini.iconName
                          : choice.backend == .claude || (choice.model ?? "").lowercased().hasPrefix("claude") ? Backend.claude.iconName : Backend.codex.iconName)
                        .resizable().scaledToFit().frame(width: 12, height: 12)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(ModelSelection.name(choice))
                        if let note, !note.isEmpty { Text(note).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(locked(choice))
        }
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background(RoundedRectangle(cornerRadius: 6).fill(selected ? Color.highlight.opacity(0.12) : .clear))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(ModelSelection.name(choice) + (selected ? ", current" : ""))
    }

    // MARK: - Amazon Bedrock

    @ViewBuilder
    private var bedrockRows: some View {
        let catalog = BedrockModels.shared
        Text("Amazon Bedrock (\(BedrockModels.region) · profile \(BedrockModels.profile)).")
            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 8).padding(.bottom, 2)
        if let err = catalog.lastError, !catalog.loadedLive {
            Text(err).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 8).padding(.bottom, 2)
        }
        let chosen = session.record.bedrockModel
        let featured = catalog.models.filter { $0.recommended || $0.id == chosen }
        let claudeModels = featured.filter(\.isClaude)
        let otherModels = featured.filter { !$0.isClaude }
        if !claudeModels.isEmpty {
            heading("Claude on Bedrock")
            ForEach(claudeModels) { model in bedrockRow(model) }
        }
        if !otherModels.isEmpty {
            heading("Amazon, Meta & other Bedrock models").padding(.top, 4)
            ForEach(otherModels) { model in bedrockRow(model) }
        }
        let more = catalog.models.filter { m in !featured.contains(where: { $0.id == m.id }) }
        if !more.isEmpty {
            DisclosureGroup("More Bedrock models (\(more.count))", isExpanded: $showHidden) {
                ForEach(more) { model in bedrockRow(model) }
            }
            .font(.callout).padding(.horizontal, 8).padding(.top, 4)
        }
    }

    private func bedrockRow(_ model: BedrockModel) -> some View {
        let selected = session.record.bedrockModel == model.id
        let locked = session.isRunning && active != .claude
        return Button {
            guard !locked else { return }
            session.setBedrockModel(model.id)
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "checkmark").font(.caption.weight(.bold))
                    .foregroundStyle(Color.highlight).opacity(selected ? 1 : 0)
                if model.isClaude {
                    Image(Backend.claude.iconName).resizable().scaledToFit().frame(width: 12, height: 12)
                } else {
                    Image(systemName: "cloud.fill").font(.caption).frame(width: 12, height: 12)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(model.name)
                    Text(model.isClaude ? "\(model.provider) · native Claude Code"
                         : model.supportsImages ? "\(model.provider) · Converse API" : "\(model.provider) · Converse API · text-only")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(locked)
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background(RoundedRectangle(cornerRadius: 6).fill(selected ? Color.highlight.opacity(0.12) : .clear))
        .accessibilityLabel(model.name + (selected ? ", current" : ""))
    }

    // MARK: - Shelby-PC

    /// The PC's Ollama models, run by this chat's agent (Claude Code or Codex).
    @ViewBuilder
    private var openModelRows: some View {
        let pc = PCModels.shared
        Text("Run on \(RemoteMachine.pc.name)'s graphics card, by \(active == .claude ? "Claude Code" : "Codex").")
            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 8).padding(.bottom, 2)
        if pc.models.isEmpty {
            Text(pc.reachable == false ? "\(RemoteMachine.pc.name) isn't reachable right now." : "Checking \(RemoteMachine.pc.name)\u{2026}")
                .font(.callout).foregroundStyle(.secondary).padding(.horizontal, 8).padding(.vertical, 4)
        } else {
            ForEach(pc.models, id: \.self) { model in
                Button { session.setOpenModel(model) } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: "checkmark").font(.caption.weight(.bold))
                            .foregroundStyle(Color.highlight).opacity(session.record.openModel == model ? 1 : 0)
                        Image(systemName: "desktopcomputer").font(.caption).frame(width: 12, height: 12)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(model)
                            if model == PCModels.recommended {
                                Text("Fits the graphics card fully; fastest").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(RoundedRectangle(cornerRadius: 6).fill(session.record.openModel == model ? Color.highlight.opacity(0.12) : .clear))
                .accessibilityLabel(model + (session.record.openModel == model ? ", current" : ""))
            }
        }
    }

    /// Where this chat's agent runs. Switching starts a new session there, caught up on the chat.
    @ViewBuilder
    private var runOnSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Run on").font(.callout.weight(.medium))
                Spacer()
                Picker("Run on", selection: Binding(get: { session.record.runOn ?? "" }, set: { session.setRunOn($0.isEmpty ? nil : $0) })) {
                    Text("This Mac").tag("")
                    Text(RemoteMachine.pc.name).tag("pc")
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .disabled(session.isRunning || (session.record.runOn == nil && PCModels.shared.reachable == false))
            }
            if PCModels.shared.reachable == false {
                Text("\(RemoteMachine.pc.name) isn't reachable right now.").font(.caption).foregroundStyle(.secondary)
            } else if session.record.runOn != nil {
                Text("Works in its own folder on the PC; new files are copied to ~/Chatterbox/PC.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: - Connection

    /// Direct through ChatGPT (hosted tools like image generation) or through EasyCLIProxy,
    /// for this chat only.
    @ViewBuilder
    private var connectionSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Connection").font(.callout.weight(.medium))
                Spacer()
                Picker("Connection", selection: Binding(get: { session.codexRoute?.rawValue ?? "" },
                                                        set: { session.setCodexRoute(CodexRoute(rawValue: $0)) })) {
                    Text("Default").tag("")
                    Text(CodexRoute.direct.title).tag(CodexRoute.direct.rawValue)
                        .disabled(session.runMachine == nil && !EasyCLIProxy.codexHasChatGPTSignIn)
                    Text(CodexRoute.proxy.title).tag(CodexRoute.proxy.rawValue)
                }
                .labelsHidden()
                .fixedSize()
                .disabled(session.isRunning)
            }
            Text(session.codexConnection.summary + (session.codexRoute != nil ? " Switching keeps this conversation." : ""))
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Effort

    /// "" (the model's default) and then each level the current model supports, lowest first.
    private var stops: [String] { [""] + ModelSelection.efforts(current) }

    private var defaultEffortName: String {
        guard active == .codex else { return "Default" }
        let model = codexModels.first { $0.model == session.record.codex?.model } ?? codexModels.first(where: \.isDefault)
        return model.map { "Default (\(ChatView.effortLabel($0.defaultEffort)))" } ?? "Default"
    }

    private func name(_ stop: String) -> String { stop.isEmpty ? defaultEffortName : ChatView.effortLabel(stop) }

    @ViewBuilder
    private var effortSection: some View {
        let stops = self.stops
        if stops.count <= 1 {
            Text("This model has no effort setting.").font(.callout).foregroundStyle(.secondary)
        } else {
            let index = Double(stops.firstIndex(of: ModelSelection.effort(session)) ?? 0)
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Effort").font(.callout.weight(.medium))
                    Spacer()
                    Text(name(stops[Int(index)])).font(.callout).foregroundStyle(.secondary)
                }
                Slider(value: Binding(get: { index }, set: { selection.setEffort(stops[Int($0.rounded())], for: session) }),
                       in: 0...Double(stops.count - 1), step: 1)
                    .accessibilityLabel("Effort")
                // Labels under each stop, spread to match the slider's ticks.
                HStack(spacing: 0) {
                    ForEach(Array(stops.enumerated()), id: \.offset) { i, stop in
                        Text(stop.isEmpty ? "Default" : ChatView.effortLabel(stop))
                            .font(.system(size: 9))
                            .foregroundStyle(i == Int(index) ? Color.primary : Color.secondary)
                            .frame(maxWidth: .infinity, alignment: i == 0 ? .leading : i == stops.count - 1 ? .trailing : .center)
                    }
                }
            }
        }
    }
}

/// Under the message box, beside the model: the current model's effort, one step per level.
/// Hidden when the model has no effort setting.
struct ComposerEffortSlider: View {
    let session: ChatSession
    let color: Color

    /// "" (the model's default), then each level the model supports, lowest first.
    private var stops: [String] {
        switch session.record.backend {
        case .claude:
            return [""] + ClaudeModels.shared.info(session.record.model).efforts
        case .codex:
            guard let codex = session.record.codex else { return [] }
            let models = CodexAppServer.shared.models
            let current = models.first { $0.model == codex.model } ?? models.first(where: \.isDefault)
            return [""] + (current?.efforts ?? ["low", "medium", "high"])
        case .gemini:
            return [""] + GeminiModels.shared.efforts
        }
    }
    private var effort: String { ModelSelection.effort(session) }
    private func set(_ value: String) { ModelSelection.shared.setEffort(value, for: session) }
    private func name(_ stop: String) -> String { stop.isEmpty ? "Default" : ChatView.effortLabel(stop) }

    var body: some View {
        let stops = self.stops
        if stops.count > 1 {
            let index = Double(stops.firstIndex(of: effort) ?? 0)
            HStack(spacing: 6) {
                Slider(value: Binding(get: { index }, set: { set(stops[Int($0.rounded())]) }),
                       in: 0...Double(stops.count - 1), step: 1)
                    .controlSize(.mini)
                    .tint(color)
                    .frame(width: CGFloat(18 * stops.count + 24))
                Text(name(stops[Int(index)]))
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(minWidth: 58, alignment: .leading)
            }
            .help("Effort: \(name(stops[Int(index)]))")
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Effort, \(name(stops[Int(index)]))")
        }
    }
}
