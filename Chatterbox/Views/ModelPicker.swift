import SwiftUI

/// The composer and toolbar open the same model picker. Each remembers the
/// last selection for switching back while the chat is open.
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
    @State private var history = PickerHistory()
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
            ModelPopover(session: session, history: history) { isOpen = false }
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

/// A Mac shortcut saves the model and effort only. The chat keeps its permissions,
/// Fast setting and run destination. The empty Codex ID follows its live default.
struct PickerSetup: Codable, Equatable {
    var name: String
    var provider: PickerProvider
    var model: String
    var effort: String

    static let key = "macModelPickerSetups"
    static func load() -> [Self] {
        if let data = AppPreferences.defaults.data(forKey: key),
           let saved = try? JSONDecoder().decode([Self].self, from: data) {
            return Array(saved.prefix(QuickModelFavorites.maxCount))
        }
        // Read existing shortcuts in place. Keep their order and custom choices.
        let old = QuickModelFavorites.load()
        return old.compactMap { fav in
            guard let provider = PickerProvider(rawValue: fav.backend) else { return nil }
            let name: String
            switch (provider, fav.model) {
            case (.claude, "opus"): name = "Writing"
            case (.codex, "gpt-6.2-sol"): name = "Deep review"
            case (.gemini, "gemini-4-neon"): name = "Visuals"
            case (.claude, "sonnet"): name = "Quick edits"
            default: name = fav.label
            }
            return Self(name: name, provider: provider, model: fav.model, effort: fav.effort)
        }
    }

    var choice: ModelChoice? {
        guard let backend = Backend(rawValue: provider.rawValue) else { return nil }
        return ModelChoice(backend: backend, model: provider == .codex && model.isEmpty ? nil : model)
    }

    func matches(_ other: Self) -> Bool {
        provider == other.provider && model == other.model && effort == other.effort
    }
}

enum PickerProvider: String, Codable, CaseIterable {
    case claude, codex, gemini, bedrock, open

    var title: String { self == .open ? "PC" : rawValue.capitalized }
    var defaultID: String? {
        switch self {
        case .codex: ""
        case .claude: "default"
        default: nil
        }
    }
}

/// Only current readings are useful for deciding whether to switch providers.
/// The shortest remaining allowance wins. The tooltip preserves every window.
struct PickerAllowance {
    let windows: [UsageWindow]
    init(_ windows: [UsageWindow], now: Date = .now) {
        self.windows = windows.filter { $0.utilization.isFinite && ($0.resetsAt ?? .distantFuture) > now }
    }
    var remaining: Double? {
        windows.map(\.utilization).max().map { max(0, min(1, 1 - $0)) }
    }
    var label: String {
        guard let remaining else { return "No data" }
        return "\(Int((remaining * 100).rounded()))% left"
    }
}

@Observable
final class PickerHistory {
    var previous: PickerSetup?
    var sessionID: UUID?
}

/// The header always describes the next message, even when browsing another provider.
struct ModelPopover: View {
    let session: ChatSession
    let history: PickerHistory
    let close: () -> Void
    @State private var provider: PickerProvider
    @State private var favorites = PickerSetup.load()
    @State private var editing: PickerSetup?
    @State private var editIndex: Int?
    @State private var setupName = ""
    @State private var setupEffort = ""
    @State private var expanded = false
    @State private var searching = false
    @State private var query = ""
    @State private var hovered: Row.ID?
    @State private var geminiInstalled = true
    @FocusState private var focus: Focus?
    private enum Focus { case picker, search, name }
    private let appearance = ReaderStyleSettings()
    private var readerStyle: ReaderStyle { appearance.style }
    @Environment(\.colorScheme) private var scheme

    init(session: ChatSession, history: PickerHistory = PickerHistory(), close: @escaping () -> Void) {
        self.session = session
        self.history = history
        self.close = close
        _provider = State(initialValue: Self.activeProvider(session))
    }

    static let size = CGSize(width: 420, height: 570)
    private var catalog: ClaudeModels { .shared }
    private var codexModels: [CodexModelInfo] { CodexAppServer.shared.models }
    private var active: Backend { session.record.backend }
    private var activeAccent: Color { readerStyle.color(for: session) }
    private var visibleProviders: [PickerProvider] {
        var list: [PickerProvider] = [.claude, .codex, .gemini]
        if BedrockModels.enabled || session.record.bedrockModel != nil { list.append(.bedrock) }
        if PCModels.enabled || session.record.openModel != nil { list.append(.open) }
        return list
    }

    private static func activeProvider(_ session: ChatSession) -> PickerProvider {
        if session.record.bedrockModel != nil { return .bedrock }
        if session.record.openModel != nil { return .open }
        return PickerProvider(rawValue: session.record.backend.rawValue) ?? .claude
    }

    private var current: PickerSetup {
        let p = Self.activeProvider(session)
        let model = session.record.bedrockModel ?? session.record.openModel
            ?? ModelSelection.current(session).model ?? (p == .gemini ? GeminiModels.shared.defaultModel : "")
        let effort = p == .open || session.usesBedrockBridge ? "" : ModelSelection.effort(session)
        return PickerSetup(name: "", provider: p, model: model, effort: effort)
    }

    private var previous: PickerSetup? {
        guard history.sessionID == session.id, let previous = history.previous,
              !previous.matches(current) else { return nil }
        return previous
    }

    private func accent(_ p: PickerProvider) -> Color {
        switch p {
        case .claude: readerStyle.claudeColor
        case .codex: readerStyle.codexColor
        case .gemini: readerStyle.geminiColor
        case .bedrock: readerStyle.bedrockColor
        case .open: ReaderStyle.pcColor
        }
    }

    private func icon(_ p: PickerProvider, size: CGFloat) -> some View {
        let image = Backend(rawValue: p.rawValue).map { Image($0.iconName) }
            ?? Image(systemName: p == .open ? "desktopcomputer" : "cloud.fill")
        return image.resizable().scaledToFit().frame(width: size, height: size).foregroundStyle(accent(p))
    }

    private func resolvedDefault(_ p: PickerProvider) -> String? {
        switch p {
        case .claude:
            guard let entry = catalog.models.first(where: { $0.value == "default" }) else { return nil }
            return catalog.models.first { $0.value != "default" && $0.resolvedModel == entry.resolvedModel }?.value
                ?? (entry.resolvedModel == "default" ? nil : entry.resolvedModel)
        case .codex: return codexModels.first(where: \.isDefault)?.model
        case .gemini: return GeminiModels.shared.defaultModel
        default: return nil
        }
    }

    private func modelName(_ setup: PickerSetup, resolve: Bool = false) -> String {
        let p = setup.provider
        var id = setup.model
        if id == p.defaultID {
            guard resolve, let actual = resolvedDefault(p) else { return "\(p.title) default" }
            id = actual
        }
        switch p {
        case .claude: return catalog.info(id).fullName
        case .codex: return CodexModelCatalog.name(id, models: codexModels)
        case .gemini: return GeminiModels.shared.name(id)
        case .bedrock: return BedrockModels.shared.displayName(for: id)
        case .open: return id
        }
    }

    private func summary(_ setup: PickerSetup) -> String {
        let name = modelName(setup)
        if setup.provider == .open || (setup.provider == .bedrock && !BedrockModels.isClaudeModel(setup.model)) { return name }
        return name + " · " + effortName(setup.effort)
    }

    private func locked(_ setup: PickerSetup) -> Bool {
        guard visibleProviders.contains(setup.provider) else { return true }
        if setup.provider == .open { return PCModels.shared.reachable == false }
        return session.isRunning && (setup.choice?.backend ?? .claude) != active
    }

    private func pick(_ setup: PickerSetup) {
        guard !locked(setup) else { return }
        let before = current
        if !before.matches(setup) {
            history.sessionID = session.id
            history.previous = before
        }
        if let choice = setup.choice {
            if session.record.openModel != nil { session.setOpenModel(nil) }
            if session.record.bedrockModel != nil { session.setBedrockModel(nil) }
            let effort = ModelSelection.closest(setup.effort, in: ModelSelection.efforts(choice))
            ModelSelection.apply(choice, effort: effort, to: session)
            ModelSelection.shared.remember(LastModel(backend: choice.backend, model: choice.model,
                                                      effort: effort.isEmpty ? nil : effort), for: session)
        } else if setup.provider == .bedrock {
            session.setBedrockModel(setup.model)
            if BedrockModels.isClaudeModel(setup.model) { session.setEffort(setup.effort) }
        } else {
            session.setOpenModel(setup.model)
        }
        provider = setup.provider
        stopSearch()
        expanded = false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            if session.isRunning {
                Text("Switch agents when this reply finishes.").font(.caption).foregroundStyle(.secondary)
            }
            quickSwitch
            if searching { searchBar } else { providerRail }
            modelList
            Divider()
            effortSection
            Divider()
            footerControls
        }
        .padding(14)
        .frame(width: Self.size.width, height: Self.size.height, alignment: .top)
        .focusable().focusEffectDisabled().focused($focus, equals: .picker)
        .onAppear { focus = .picker }
        .onKeyPress(.return) {
            guard focus == .picker, editing == nil else { return .ignored }
            close()
            return .handled
        }
        .onKeyPress("/") {
            guard !searching, editing == nil else { return .ignored }
            startSearch()
            return .handled
        }
        .task { await catalog.refresh() }
        .task { await CodexAppServer.shared.refreshModelsIfStale() }
        .task { await GeminiModels.shared.refresh() }
        .task { geminiInstalled = await Task.detached(priority: .utility) { GeminiACPProcess.locateBinary() != nil }.value }
        .task { await PCModels.shared.refresh() }
        .task { await BedrockModels.shared.refresh() }
        .task { await refreshUsage() }
    }

    private var header: some View {
        let setup = current
        return HStack(spacing: 9) {
            icon(setup.provider, size: 23)
                .frame(width: 41, height: 41)
                .background(activeAccent.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
            VStack(alignment: .leading, spacing: 2) {
                Text("Next message · " + setup.provider.title + (setup.model == setup.provider.defaultID ? " default" : ""))
                    .font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    Text(modelName(setup, resolve: true)).font(.system(size: 17, weight: .semibold)).lineLimit(1)
                        .help(modelName(setup, resolve: true))
                    if !stops.isEmpty {
                        Text(effortName(setup.effort)).font(.callout.weight(.medium)).foregroundStyle(activeAccent).fixedSize()
                    }
                }
            }
            Spacer(minLength: 0)
            Button { if let previous { pick(previous) } } label: { Image(systemName: "arrow.left.arrow.right") }
                .disabled(previous.map(locked) ?? true)
                .help(previous.map { "Switch back to " + summary($0) } ?? "No previous model in this chat")
                .accessibilityLabel("Switch back")
            Button { searching ? stopSearch() : startSearch() } label: { Image(systemName: "magnifyingglass") }
                .help("Search all models (/)").accessibilityLabel("Search all models")
            Button {
                Task {
                    async let usage: Void = refreshUsage(force: true)
                    async let claude: Void = catalog.refresh(force: true)
                    async let codex: Void = CodexAppServer.shared.refreshModelsIfStale(force: true)
                    async let gemini: Void = GeminiModels.shared.refresh(force: true)
                    async let bedrock: Void = BedrockModels.shared.refresh(force: true)
                    async let pc: Void = PCModels.shared.refresh(force: true)
                    _ = await (usage, claude, codex, gemini, bedrock, pc)
                }
            } label: { Image(systemName: "arrow.clockwise") }
                .help("Refresh model lists and usage").accessibilityLabel("Refresh Lists")
        }
        .buttonStyle(.borderless)
    }

    // MARK: - Named shortcuts

    private var quickSwitch: some View {
        VStack(spacing: 6) {
            HStack {
                Text("Quick Switch").font(.system(size: 13, weight: .semibold))
                Spacer()
                Button { edit(current) } label: { Label("Save setup", systemImage: "plus") }
                    .buttonStyle(.plain).font(.callout).foregroundStyle(.secondary)
                    .accessibilityLabel("Save setup")
                    .popover(isPresented: Binding(get: { editing != nil }, set: { if !$0 { editing = nil } })) {
                        setupEditor
                    }
            }
            if !favorites.isEmpty {
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 6) {
                    ForEach(favorites.indices, id: \.self) { index in
                        shortcut(favorites[index], index: index)
                    }
                }
            }
        }
        .contextMenu { resetButton }
    }

    private func shortcut(_ setup: PickerSetup, index: Int) -> some View {
        let selected = current.matches(setup)
        let color = accent(setup.provider)
        return Button { pick(setup) } label: {
            HStack(spacing: 8) {
                icon(setup.provider, size: 18)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 3) {
                        Text(setup.name).font(.body.weight(.semibold))
                        Spacer(minLength: 0)
                        Text("⌥⌘\(index + 1)").font(.system(size: 10)).foregroundStyle(.secondary).fixedSize()
                    }
                    HStack(spacing: 4) {
                        Text(modelName(setup)).truncationMode(.middle).foregroundStyle(.secondary)
                        if !effortLevels(for: setup).isEmpty {
                            Text(effortName(setup.effort)).fontWeight(.semibold).fixedSize()
                                .foregroundStyle(color)
                        }
                    }
                    .font(.system(size: 11))
                }
            }
            .lineLimit(1).padding(.horizontal, 9)
            .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
            .background(selected ? color.opacity(0.13) : Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(selected ? color.opacity(0.6) : Color.primary.opacity(0.07)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .keyboardShortcut(KeyEquivalent(Character(String(index + 1))), modifiers: [.option, .command])
        .disabled(locked(setup))
        .help(setup.name + " · " + summary(setup))
        .accessibilityLabel("Quick Switch: " + setup.name)
        .accessibilityValue(summary(setup))
        .contextMenu {
            Button("Edit preset…") { edit(setup, at: index) }
            Button("Remove from Quick Switch") {
                favorites.remove(at: index)
                saveFavorites()
            }
            resetButton
        }
    }

    private var resetButton: some View {
        Button("Reset Quick Switch") {
            AppPreferences.defaults.removeObject(forKey: PickerSetup.key)
            favorites = PickerSetup.load()
        }
    }

    private func saveFavorites() {
        if let data = try? JSONEncoder().encode(favorites) {
            AppPreferences.defaults.set(data, forKey: PickerSetup.key)
        }
    }

    private func edit(_ setup: PickerSetup, at index: Int? = nil) {
        // Saving a new effort for a model must never implicitly overwrite a preset.
        editIndex = index
        setupName = editIndex.map { favorites[$0].name } ?? ""
        setupEffort = ModelSelection.closest(setup.effort, in: effortLevels(for: setup))
        editing = setup
    }

    private func effortLevels(for setup: PickerSetup) -> [String] {
        if let choice = setup.choice { return ModelSelection.efforts(choice).filter { !$0.isEmpty } }
        if setup.provider == .bedrock && BedrockModels.isClaudeModel(setup.model) {
            return ["low", "medium", "high"]
        }
        return []
    }

    @ViewBuilder private var setupEditor: some View {
        if let setup = editing {
            VStack(alignment: .leading, spacing: 10) {
                let levels = effortLevels(for: setup)
                Text(modelName(setup)).font(.headline)
                TextField("Name this setup", text: $setupName)
                    .focused($focus, equals: .name)
                    .onAppear { focus = .name }
                if !levels.isEmpty {
                    Picker("Effort", selection: $setupEffort) {
                        Text("Auto").tag("")
                        ForEach(levels, id: \.self) { level in
                            Text(ChatView.effortLabel(level)).tag(level)
                        }
                    }
                    .pickerStyle(.menu)
                }
                if setup.name.isEmpty && favorites.count == QuickModelFavorites.maxCount {
                    Picker("Replace", selection: $editIndex) {
                        Text("Choose a shortcut").tag(nil as Int?)
                        ForEach(favorites.indices, id: \.self) { i in
                            Text(favorites[i].name + " · " + summary(favorites[i])).tag(Optional(i))
                        }
                    }
                }
                Text("Fast mode and permissions stay with the chat.").font(.caption).foregroundStyle(.secondary)
                HStack {
                    Spacer()
                    Button("Cancel") { editing = nil }.keyboardShortcut(.cancelAction)
                    Button("Save") {
                        var saved = setup
                        saved.effort = setupEffort
                        saved.name = setupName.trimmingCharacters(in: .whitespacesAndNewlines)
                        if let editIndex { favorites[editIndex] = saved } else { favorites.append(saved) }
                        saveFavorites()
                        editing = nil
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(setupName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                              || (editIndex == nil && favorites.count >= QuickModelFavorites.maxCount))
                }
            }
            .padding(14).frame(width: 280)
        }
    }

    // MARK: - Provider limits

    private func refreshUsage(force: Bool = false) async {
        guard RuntimeClient.usesDaemon else { return }
        await UsageMeter.fetchFromService()
        // A fresh service may not have run a Codex or Gemini turn yet.
        // Both CLIs support reading limits without sending a chat message.
        guard !Task.isCancelled else { return }
        let limits = UsageLimits.shared
        if force || PickerAllowance(limits.gemini).windows.isEmpty {
            GeminiUsage.shared.refreshIfStale()
        }
        if (force || PickerAllowance(limits.codex).windows.isEmpty), ChatSession.codexHasChatGPTSignIn,
           let reply = try? await CodexAppServer.shared.request("account/rateLimits/read", .null, timeout: .seconds(5)),
           !Task.isCancelled {
            limits.updateCodex(reply["rateLimits"])
        }
    }

    private var providerRail: some View {
        HStack(spacing: 2) {
            ForEach(visibleProviders, id: \.self) { p in
                providerTab(p)
            }
        }
        .overlay(alignment: .bottom) { Divider() }
    }

    private func providerTab(_ p: PickerProvider) -> some View {
        let backend = Backend(rawValue: p.rawValue)
        let limits = PickerAllowance(backend.map { UsageLimits.shared.windows(for: $0) } ?? [])
        let color = accent(p)
        let label = p == .bedrock ? "Metered" : p == .open ? "Local" : limits.label
        let detail = limits.windows.map { $0.label + " · " + UsageBar.detail($0) }.joined(separator: "\n")
        let empty = p == .claude ? "Limits appear after your next Claude reply." : "No current limits reported"
        let hint = detail.isEmpty ? (backend == nil ? label : empty) : detail
        return Button {
            expanded = false
            provider = p
        } label: {
            VStack(spacing: 4) {
                HStack(spacing: 5) {
                    icon(p, size: 14)
                    Text(p.title).font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(provider == p ? Color.primary : Color.secondary)
                }
                HStack(spacing: 5) {
                    if let left = limits.remaining {
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.primary.opacity(0.14))
                            Capsule().fill(left <= 0.1 ? Color.orange : color).frame(width: 24 * left)
                        }
                        .frame(width: 24, height: 4)
                    }
                    Text(label).font(.system(size: 10.5).monospacedDigit())
                        .foregroundStyle((limits.remaining ?? 1) <= 0.1 ? Color.orange : Color.secondary)
                }
                .frame(height: 13)
                Capsule().fill(provider == p ? color : .clear).frame(height: 2)
            }
            .lineLimit(1).minimumScaleFactor(0.85).frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(hint)
        .accessibilityLabel(p.title).accessibilityValue(hint)
        .accessibilityAddTraits(provider == p ? .isSelected : [])
    }

    // MARK: - One catalog for browsing and search

    struct Row: Identifiable {
        let provider: PickerProvider
        let model: String
        let title: String
        var detail = ""
        var extra = false
        var id: String { provider.rawValue + "|" + model }
    }

    private func rows(_ p: PickerProvider) -> [Row] {
        let selected = current.provider == p ? current.model : nil
        switch p {
        case .claude:
            var all = catalog.models.filter { $0.value != "default" }
            if let id = selected, id != "default", !all.contains(where: { $0.value == id || $0.resolvedModel == id }) {
                all.insert(.unknown(id), at: 0)
            }
            let split = ClaudeModels.partition(all, including: selected.map { catalog.info($0).value })
            return (split.current + split.older).map {
                Row(provider: p, model: $0.value, title: $0.fullName, detail: $0.summary, extra: split.older.contains($0))
            }
        case .codex:
            let shown = CodexModelCatalog.entries(codexModels, chosen: selected)
                .filter { $0.isCurrent || $0.id == selected }
            let all = CodexModelCatalog.entries(codexModels.map { var m = $0; m.hidden = false; return m }, chosen: selected)
            let ids = Set(shown.map(\.id))
            return (shown + all.filter { !ids.contains($0.id) }).map {
                Row(provider: p, model: $0.id, title: $0.name, detail: $0.isClaude ? "Claude via Codex" : "", extra: !ids.contains($0.id))
            }
        case .gemini:
            return GeminiModels.shared.models.map { Row(provider: p, model: $0.id, title: $0.name) }
        case .bedrock:
            return BedrockModels.shared.models.map {
                Row(provider: p, model: $0.id, title: $0.name,
                    detail: $0.provider + ($0.isClaude ? " · native" : $0.supportsImages ? " · Converse" : " · text only"),
                    extra: !$0.recommended && $0.id != selected)
            }
        case .open:
            return PCModels.shared.models.map { Row(provider: p, model: $0, title: $0, detail: $0 == PCModels.recommended ? "Recommended" : "") }
        }
    }

    private var results: [Row] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return visibleProviders.flatMap { rows($0) }.filter {
            term.isEmpty || "\($0.provider.title) \($0.title) \($0.model) \($0.detail)".localizedCaseInsensitiveContains(term)
        }
    }

    private func startSearch() {
        searching = true
        focus = .search
    }

    private func stopSearch() {
        searching = false
        query = ""
        focus = .picker
    }

    private var searchBar: some View {
        HStack {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Search all providers and models", text: $query)
                .textFieldStyle(.plain).focused($focus, equals: .search)
                .onSubmit { if let first = results.first { pick(setup(for: first)) } }
                .onExitCommand { stopSearch() }
            Button { stopSearch() } label: { Image(systemName: "xmark.circle.fill") }
                .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("Close search")
        }
        .padding(.horizontal, 10).frame(height: 38)
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 9))
    }

    private func setup(for row: Row) -> PickerSetup {
        var setup = PickerSetup(name: "", provider: row.provider, model: row.model, effort: current.effort)
        if let choice = setup.choice {
            setup.effort = ModelSelection.closest(setup.effort, in: ModelSelection.efforts(choice))
        } else if row.provider == .open || !BedrockModels.isClaudeModel(row.model) {
            setup.effort = ""
        }
        return setup
    }

    private var modelList: some View {
        let all = searching ? results : rows(provider)
        let extra = all.filter(\.extra).count
        let shown = searching || expanded ? all : all.filter { !$0.extra }
        return VStack(spacing: 3) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        if !searching { catalogStatus }
                        if shown.isEmpty {
                            Text(searching ? "No matching models" : "No models to show. Try Refresh Lists.")
                                .font(.callout).foregroundStyle(.secondary).padding(8)
                        }
                        ForEach(shown) { row in
                            modelRow(row).id(row.id)
                        }
                    }
                }
                .id(searching ? "search:" + query : provider.rawValue)
                .onChange(of: expanded) {
                    let row = expanded ? shown.first(where: \.extra) : shown.first
                    if let row { proxy.scrollTo(row.id, anchor: .top) }
                }
            }
            if !searching {
                HStack {
                    if extra > 0 {
                        Button { expanded.toggle() } label: {
                            HStack(spacing: 5) {
                                Text(expanded ? "Show fewer" : "More models (\(extra))")
                                Image(systemName: expanded ? "chevron.up" : "chevron.down").imageScale(.small)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                    Spacer()
                    if let id = provider.defaultID {
                        followDefault(id)
                    }
                }
                .font(.callout).foregroundStyle(.secondary).padding(.horizontal, 6)
            }
        }
        .frame(maxHeight: .infinity)
    }

    @ViewBuilder private var catalogStatus: some View {
        if provider == .bedrock {
            Text("Amazon Bedrock · \(BedrockModels.region) · \(BedrockModels.profile)")
                .font(.caption).foregroundStyle(.secondary)
            if let error = BedrockModels.shared.lastError, !BedrockModels.shared.loadedLive {
                Text(error).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
        } else if provider == .gemini, !geminiInstalled {
            Text("Install Antigravity CLI (agy) to use Gemini.").font(.caption).foregroundStyle(.secondary)
        } else if provider == .open {
            Text(PCModels.shared.reachable == false ? "PC unavailable" : "Runs on \(RemoteMachine.pc.name)")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func followDefault(_ id: String) -> some View {
        let following = current.provider == provider && current.model == id
        let resolved = resolvedDefault(provider)
        let proposed = PickerSetup(name: "", provider: provider, model: id, effort: current.effort)
        return Toggle("Follow \(provider.title) default", isOn: Binding(
            get: { following },
            set: { on in
                var setup = proposed
                if !on {
                    guard let resolved else { return }
                    setup.model = resolved
                }
                pick(setup)
            }))
            .toggleStyle(.switch).controlSize(.small).tint(accent(provider))
            .disabled(locked(proposed) || (following && resolved == nil))
            .help("Follow future default changes, or turn off to keep the current model.")
    }

    private func modelRow(_ row: Row) -> some View {
        let p = row.provider
        let target = setup(for: row)
        let isDefault = resolvedDefault(p) == row.model
        let follows = current.provider == p && current.model == p.defaultID
        let selected = current.provider == p && (follows ? isDefault :
            (p == .claude ? catalog.info(current.model).value == row.model : current.model == row.model))
        let color = selected ? activeAccent : accent(p)
        return Button { pick(target) } label: {
            HStack(spacing: 8) {
                Image(systemName: "checkmark").font(.system(size: 11, weight: .bold))
                    .foregroundStyle(color).opacity(selected ? 1 : 0).frame(width: 15)
                Text(row.title).font(.body.weight(selected ? .semibold : .medium)).lineLimit(1)
                Spacer(minLength: 3)
                if searching {
                    Text(p.title).foregroundStyle(accent(p)).font(.caption)
                } else if isDefault {
                    Text(follows ? "Following default" : "Default").font(.callout)
                        .foregroundStyle(selected ? color : Color.secondary)
                } else if row.detail == "Claude via Codex" {
                    Text("Proxy").font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 10).frame(height: 30)
            .background(selected ? color.opacity(0.16) : Color.primary.opacity(hovered == row.id ? 0.06 : 0),
                        in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).disabled(locked(target))
        .onHover { hover in hovered = hover ? row.id : nil }
        .help([row.title, row.detail, row.model].filter { !$0.isEmpty }.joined(separator: "\n"))
        .accessibilityLabel(row.title)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .contextMenu { Button("Save to Quick Switch…") { edit(target) } }
    }

    // MARK: - Effort

    private var stops: [String] {
        effortLevels(for: current)
    }

    private func effortName(_ effort: String) -> String {
        effort.isEmpty ? "Auto" : ModelTierBadge.shortEffort(effort)
    }

    @ViewBuilder private var effortSection: some View {
        let levels = stops
        if levels.isEmpty {
            Text("This model has no effort setting.").font(.caption).foregroundStyle(.secondary)
        } else {
            let selected = levels.contains(current.effort) ? current.effort : ""
            let common = [""] + levels.filter { ["low", "medium", "high"].contains($0) }
            let other = levels.filter { !common.contains($0) }
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Effort").font(.body.weight(.semibold))
                    Spacer()
                    if provider != current.provider || searching {
                        Text("Applies to " + modelName(current, resolve: true)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                HStack(spacing: 2) {
                    ForEach(common, id: \.self) { level in
                        Button { ModelSelection.shared.setEffort(level, for: session) } label: {
                            effortSegment(effortName(level), selected: selected == level)
                        }
                        .buttonStyle(.plain).accessibilityLabel("Effort: " + effortName(level))
                    }
                    if !other.isEmpty {
                        Menu {
                            ForEach(other, id: \.self) { level in
                                Button { ModelSelection.shared.setEffort(level, for: session) } label: {
                                    Label(ChatView.effortLabel(level), systemImage: level == selected ? "checkmark" : "circle")
                                }
                            }
                        } label: {
                            effortSegment(other.contains(selected) ? effortName(selected) : "More",
                                          selected: other.contains(selected), menu: true)
                        }
                        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
                    }
                }
                .padding(3).background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 10))
            }
        }
    }

    private func effortSegment(_ title: String, selected: Bool, menu: Bool = false) -> some View {
        HStack(spacing: 3) {
            Text(title)
            if menu { Image(systemName: "chevron.down").imageScale(.small) }
        }
        .font(.system(size: 12, weight: .medium)).lineLimit(1).minimumScaleFactor(0.8)
        .frame(maxWidth: .infinity, minHeight: 26)
        .foregroundStyle(selected ? (scheme == .dark ? Color.black : Color.white) : Color.secondary)
        .background(selected ? Color.primary : Color.clear, in: RoundedRectangle(cornerRadius: 7))
        .contentShape(Rectangle())
    }

    // MARK: - Compact Footer Controls (Fast Mode + Permissions + Run On)

    @ViewBuilder
    private var footerControls: some View {
        let showFast = session.supportsFastMode && session.record.openModel == nil && session.record.bedrockModel == nil
        let showRunOn = PCModels.shared.reachable != false || session.record.runOn != nil
        let mode = session.mode
        let modes = PermissionModes.modes(for: active)

        HStack(spacing: 6) {
            if showFast {
                Toggle(isOn: Binding(get: { session.fastMode }, set: { session.setFastMode($0) })) {
                    HStack(spacing: 4) {
                        Image(systemName: "bolt.fill").foregroundStyle(session.fastMode ? Color.orange : Color.secondary)
                        Text("Fast")
                    }
                }
                .toggleStyle(.switch).controlSize(.small).tint(.orange).fixedSize()
                .help(session.fastModeNote)
                .accessibilityLabel("Fast mode")
                Spacer(minLength: 0)
            }

            if session.record.isReadOnlySidechat {
                HStack(spacing: 4) {
                    Image(systemName: PermissionModes.sidechatSystemImage)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                    Text(PermissionModes.sidechatTitle)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 3.5)
                .background(Capsule().fill(Color.primary.opacity(0.06)))
                .help(PermissionModes.sidechatDetail)
            } else {
                Menu {
                    ForEach(modes) { option in
                        Button {
                            session.setMode(option.id)
                        } label: {
                            HStack {
                                Label(option.title, systemImage: option.systemImage)
                                if option.id == mode.id {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: mode.systemImage)
                            .font(.system(size: 10.5))
                            .foregroundStyle(mode.isUnrestricted ? Color.orange : Color.secondary)
                        Text(mode.title)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(mode.isUnrestricted ? Color.orange : .primary)
                            .lineLimit(1)
                    }
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("Permissions: \(mode.title) — \(mode.detail)")
            }

            Spacer(minLength: 0)

            if showRunOn {
                let onPC = session.record.runOn != nil
                Menu {
                    Button { session.setRunOn(nil) } label: {
                        Label("This Mac", systemImage: onPC ? "laptopcomputer" : "checkmark")
                    }
                    Button { session.setRunOn("pc") } label: {
                        Label(RemoteMachine.pc.name, systemImage: onPC ? "checkmark" : "desktopcomputer")
                    }
                    .disabled(!onPC && PCModels.shared.reachable == false)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: onPC ? "desktopcomputer" : "laptopcomputer")
                            .font(.system(size: 10.5))
                            .foregroundStyle(onPC ? Color.cyan : Color.secondary)
                        Text(onPC ? RemoteMachine.pc.name : "Mac")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(onPC ? .primary : .secondary)
                    }
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .disabled(session.isRunning)
                .help(onPC ? "Running on \(RemoteMachine.pc.name); new files copy to ~/Chatterbox/PC." : "Running on this Mac.")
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
