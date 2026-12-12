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

/// Concept A model picker: 1-tap Quick Switch favorites, compact provider rail,
/// 2-column model grid, segmented effort bar, and Fast/Permissions footer.
/// Nothing changes until the next message, so there's no confirm: click away, Esc or Return.
struct ModelPopover: View {
    let session: ChatSession
    let close: () -> Void
    /// Which list shows: Claude's, Codex's, Gemini's, Bedrock's, or the PC's open models.
    @State private var provider: ModelProvider
    @State private var favorites: [QuickModelFavorite] = QuickModelFavorites.load()
    @State private var showHidden = false
    @State private var showHiddenClaude = false
    @State private var hoveredCardKey: String?
    @State private var hoveredFavoriteID: String?
    @FocusState private var focused: Bool
    // The transcript's readerStyle environment doesn't reach the composer popover.
    // Observe the same Appearance preferences as the model pill.
    private let appearance = ReaderStyleSettings()
    private var readerStyle: ReaderStyle { appearance.style }

    enum ModelProvider: String, CaseIterable { case claude, codex, gemini, bedrock, open }

    init(session: ChatSession, close: @escaping () -> Void) {
        self.session = session
        self.close = close
        _provider = State(initialValue: session.record.bedrockModel != nil ? .bedrock
                          : session.record.openModel != nil ? .open
                          : ModelProvider(rawValue: session.record.backend.rawValue) ?? .claude)
    }

    /// One size whatever the lists: NSPopover resizing after it's on screen can leave the
    /// content shifted past its edge. The model grid takes up the slack.
    static let size = CGSize(width: 420, height: 530)

    private var catalog: ClaudeModels { .shared }
    private var selection: ModelSelection { .shared }
    private var codexModels: [CodexModelInfo] { CodexAppServer.shared.models }
    private var active: Backend { session.record.backend }
    private var current: ModelChoice { ModelSelection.current(session) }
    private let gridColumns = [GridItem(.flexible(), spacing: 7), GridItem(.flexible(), spacing: 7)]

    private func accent(for provider: ModelProvider) -> Color {
        switch provider {
        case .claude: readerStyle.claudeColor
        case .codex: readerStyle.codexColor
        case .gemini: readerStyle.geminiColor
        case .bedrock: readerStyle.bedrockColor
        case .open: ReaderStyle.pcColor
        }
    }

    private var activeAccent: Color {
        readerStyle.color(for: session)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if session.isRunning {
                Label("Switching agents waits until the current reply finishes.", systemImage: "hourglass")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            quickSwitchSection

            providerRail

            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    switch provider {
                    case .claude: claudeGrid
                    case .codex: codexGrid
                    case .gemini: geminiGrid
                    case .bedrock: bedrockGrid
                    case .open: openModelGrid
                    }
                }
                .padding(.vertical, 2)
            }
            .frame(minHeight: 150, maxHeight: .infinity)

            Divider()

            if session.record.openModel != nil {
                Text("Open models run on \(RemoteMachine.pc.name)'s graphics card at medium effort.")
                    .font(.caption).foregroundStyle(.secondary)
            } else if session.usesBedrockBridge {
                Text("Runs on Amazon Bedrock (\(BedrockModels.region)) via Converse API.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                effortSection
            }

            footerControls

            HStack {
                Text("Applies from your next message.")
                    .font(.system(size: 10.5)).foregroundStyle(.secondary)
                Spacer()
                Button("Refresh Lists") {
                    Task {
                        await catalog.refresh(force: true)
                        await CodexAppServer.shared.refreshModelsIfStale(force: true)
                        await GeminiModels.shared.refresh(force: true)
                        await BedrockModels.shared.refresh(force: true)
                    }
                }
                .buttonStyle(.link).font(.system(size: 10.5))
            }
        }
        .padding(14)
        .frame(width: Self.size.width, height: Self.size.height, alignment: .top)
        // Return closes, as Esc does.
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onAppear {
            focused = true
            favorites = QuickModelFavorites.load()
        }
        .onKeyPress(.return) { close(); return .handled }
        .task { await catalog.refresh(force: false) }
        .task { await CodexAppServer.shared.refreshModelsIfStale(force: false) }
        .task { await GeminiModels.shared.refresh(force: false) }
        .task { await PCModels.shared.refresh() }
        .task { await BedrockModels.shared.refresh() }
    }

    // MARK: - Quick Switch

    @ViewBuilder
    private var quickSwitchSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("QUICK SWITCH")
                    .font(.system(size: 10, weight: .semibold))
                    .tracking(0.6)
                    .foregroundStyle(.secondary)
                Spacer()
                if favorites != QuickModelFavorites.defaults {
                    Button("Reset") {
                        favorites = QuickModelFavorites.reset()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
                } else {
                    Text("1-tap")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                }
            }

            if favorites.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "star")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                    Text("Click ☆ on any model card to pin it here.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.04)))
            } else {
                LazyVGrid(columns: gridColumns, spacing: 6) {
                    ForEach(favorites) { fav in
                        quickSwitchPill(fav)
                    }
                }
            }
        }
    }

    private func favoriteChoice(_ fav: QuickModelFavorite) -> ModelChoice {
        let backend = Backend(rawValue: fav.backend) ?? .claude
        let model: String? = (backend == .codex && fav.model.isEmpty) ? nil : fav.model
        return ModelChoice(backend: backend, model: model)
    }

    private func favoriteTitle(_ fav: QuickModelFavorite) -> String {
        let choice = favoriteChoice(fav)
        switch choice.backend {
        case .claude:
            if !catalog.models.isEmpty {
                let info = catalog.info(choice.model ?? "default")
                if info.displayName.lowercased() != fav.model.lowercased() {
                    return info.fullName
                }
            }
            return fav.label
        case .codex:
            if choice.model == nil { return "Codex default" }
            if !codexModels.isEmpty {
                return CodexModelCatalog.name(fav.model, models: codexModels)
            }
            return fav.label
        case .gemini:
            if !GeminiModels.shared.models.isEmpty {
                return GeminiModels.shared.name(choice.model)
            }
            return fav.label
        }
    }

    private func isFavoriteActive(_ fav: QuickModelFavorite) -> Bool {
        guard session.record.openModel == nil, session.record.bedrockModel == nil else { return false }
        let choice = favoriteChoice(fav)
        guard choice.backend == active else { return false }
        let modelMatches: Bool = switch choice.backend {
        case .claude:
            catalog.sameModel(session.record.model, choice.model ?? "default")
        case .codex:
            (session.record.codex?.model ?? "") == (choice.model ?? "")
        case .gemini:
            (session.record.gemini?.model ?? GeminiModels.shared.defaultModel) == (choice.model ?? GeminiModels.shared.defaultModel)
        }
        guard modelMatches else { return false }
        let currentEffort = ModelSelection.effort(session)
        return fav.effort.isEmpty ? currentEffort.isEmpty : currentEffort == fav.effort
    }

    private func pickFavorite(_ fav: QuickModelFavorite) {
        let choice = favoriteChoice(fav)
        guard !locked(choice) else { return }
        if session.record.openModel != nil { session.setOpenModel(nil) }
        if session.record.bedrockModel != nil { session.setBedrockModel(nil) }
        let resolvedEffort = ModelSelection.closest(fav.effort, in: ModelSelection.efforts(choice))
        ModelSelection.apply(choice, effort: resolvedEffort, to: session)
        selection.remember(LastModel(backend: choice.backend, model: choice.model, effort: resolvedEffort.isEmpty ? nil : resolvedEffort), for: session)
        provider = ModelProvider(rawValue: choice.backend.rawValue) ?? provider
    }

    private func quickSwitchPill(_ fav: QuickModelFavorite) -> some View {
        let choice = favoriteChoice(fav)
        let selected = isFavoriteActive(fav)
        let color = selected ? activeAccent : readerStyle.color(for: choice.backend)
        let isLocked = locked(choice)
        let hovering = hoveredFavoriteID == fav.id

        return Button { pickFavorite(fav) } label: {
            HStack(spacing: 6) {
                Image(choice.backend.iconName)
                    .resizable().scaledToFit()
                    .frame(width: 12, height: 12)
                    .foregroundStyle(color)

                VStack(alignment: .leading, spacing: 1) {
                    Text(favoriteTitle(fav))
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text("\(choice.backend.label) \u{00B7} \(ModelTierBadge.shortEffort(fav.effort))")
                        .font(.system(size: 10))
                        .foregroundStyle(selected ? color : .secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 0)

                if selected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(color)
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(selected ? color.opacity(0.16) : Color.primary.opacity(hovering ? 0.08 : 0.045))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(selected ? color.opacity(0.85) : Color.primary.opacity(hovering ? 0.16 : 0.08), lineWidth: selected ? 1.2 : 0.8)
            )
            .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .disabled(isLocked)
        .opacity(isLocked ? 0.45 : 1)
        .onHover { hoveredFavoriteID = $0 ? fav.id : (hoveredFavoriteID == fav.id ? nil : hoveredFavoriteID) }
        .contextMenu {
            Button("Remove from Quick Switch", role: .destructive) {
                favorites = QuickModelFavorites.toggle(fav, in: favorites)
            }
            if favorites != QuickModelFavorites.defaults {
                Button("Reset Quick Switch Defaults") {
                    favorites = QuickModelFavorites.reset()
                }
            }
        }
        .help("\(favoriteTitle(fav)) · \(ModelTierBadge.shortEffort(fav.effort)) (right-click to remove)")
    }

    // MARK: - Provider Rail

    private var visibleProviders: [ModelProvider] {
        var list: [ModelProvider] = [.claude, .codex, .gemini]
        if BedrockModels.enabled || session.record.bedrockModel != nil { list.append(.bedrock) }
        if PCModels.enabled || session.record.openModel != nil { list.append(.open) }
        return list
    }

    private func providerTitle(_ p: ModelProvider) -> String {
        switch p {
        case .claude: "Claude"
        case .codex: "Codex"
        case .gemini: "Gemini"
        case .bedrock: "Bedrock"
        case .open: "PC"
        }
    }

    private var providerRail: some View {
        HStack(spacing: 3) {
            ForEach(visibleProviders, id: \.self) { p in
                let isSelected = provider == p
                let color = accent(for: p)
                Button { provider = p } label: {
                    HStack(spacing: 4) {
                        providerIcon(p, color: color)
                        Text(providerTitle(p))
                            .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                            .foregroundStyle(isSelected ? .primary : .secondary)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 5)
                    .padding(.horizontal, 4)
                    .background(
                        RoundedRectangle(cornerRadius: 6.5)
                            .fill(isSelected ? color.opacity(0.16) : .clear)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6.5)
                            .strokeBorder(isSelected ? color.opacity(0.6) : .clear, lineWidth: 1)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(p == .open ? "Open models" : providerTitle(p))
            }
        }
        .padding(3)
        .background(RoundedRectangle(cornerRadius: 9).fill(Color.primary.opacity(0.055)))
    }

    @ViewBuilder
    private func providerIcon(_ p: ModelProvider, color: Color) -> some View {
        switch p {
        case .claude:
            Image(Backend.claude.iconName).resizable().scaledToFit().frame(width: 11, height: 11).foregroundStyle(color)
        case .codex:
            Image(Backend.codex.iconName).resizable().scaledToFit().frame(width: 11, height: 11).foregroundStyle(color)
        case .gemini:
            Image(Backend.gemini.iconName).resizable().scaledToFit().frame(width: 11, height: 11).foregroundStyle(color)
        case .bedrock:
            Image(systemName: "cloud.fill").font(.system(size: 10)).foregroundStyle(color)
        case .open:
            Image(systemName: "desktopcomputer").font(.system(size: 10)).foregroundStyle(color)
        }
    }

    private func heading(_ title: String) -> some View {
        Text(title).font(.system(size: 10.5, weight: .semibold)).foregroundStyle(.secondary)
            .padding(.horizontal, 2).padding(.top, 2)
    }

    /// A model from the other agent can't be picked while a reply runs.
    private func locked(_ choice: ModelChoice) -> Bool { session.isRunning && choice.backend != active }

    private func pick(_ choice: ModelChoice) {
        guard !locked(choice) else { return }
        if session.record.openModel != nil { session.setOpenModel(nil) }
        if session.record.bedrockModel != nil { session.setBedrockModel(nil) }
        selection.choose(choice, for: session)
    }

    private func togglePin(_ choice: ModelChoice, displayName: String) {
        let modelID = choice.model ?? ""
        let effort: String = if choice == current {
            ModelSelection.effort(session)
        } else {
            ModelSelection.closest(ModelSelection.effort(session), in: ModelSelection.efforts(choice))
        }
        let item = QuickModelFavorite(backend: choice.backend.rawValue, model: modelID, effort: effort, label: displayName)
        favorites = QuickModelFavorites.toggle(item, in: favorites)
    }

    // MARK: - Models (2-Column Grid)

    private var claudeCurrent: ClaudeCodeModel { catalog.info(session.record.model) }

    @ViewBuilder
    private var claudeGrid: some View {
        let current = claudeCurrent
        let all = catalog.models.contains { $0.value == current.value } ? catalog.models : [current] + catalog.models
        let split = ClaudeModels.partition(all, including: active == .claude ? current.value : nil)
        LazyVGrid(columns: gridColumns, spacing: 7) {
            ForEach(split.current) { m in
                let choice = ModelChoice(backend: .claude, model: m.value)
                let title = m.value == "default" ? ModelSelection.name(choice) : m.fullName
                let badge = ModelTierBadge.badge(backend: "claude", id: m.value, name: title, isDefault: m.value == "default")
                modelCard(choice, title: title, detail: m.summary, badge: badge)
            }
        }
        if !split.older.isEmpty {
            DisclosureGroup("More Claude models (\(split.older.count))", isExpanded: $showHiddenClaude) {
                LazyVGrid(columns: gridColumns, spacing: 7) {
                    ForEach(split.older) { m in
                        let choice = ModelChoice(backend: .claude, model: m.value)
                        let badge = ModelTierBadge.badge(backend: "claude", id: m.value, name: m.fullName)
                        modelCard(choice, title: m.fullName, detail: m.summary, badge: badge)
                    }
                }
                .padding(.top, 6)
            }
            .font(.caption.weight(.medium)).foregroundStyle(.secondary)
            .padding(.horizontal, 2).padding(.top, 2)
        }
    }

    @ViewBuilder
    private var codexGrid: some View {
        let chosen = active == .codex ? session.record.codex?.model : nil
        let fallback = codexModels.first(where: \.isDefault).map { CodexModelCatalog.name($0.model, models: codexModels) }
        let entries = CodexModelCatalog.entries(codexModels, chosen: chosen)
        let shown = entries.filter { $0.isCurrent || $0.model.model == chosen }
        let primaryGPT = shown.filter { !$0.isClaude }

        LazyVGrid(columns: gridColumns, spacing: 7) {
            modelCard(
                ModelChoice(backend: .codex, model: nil),
                title: "Codex default",
                detail: fallback.map { "Currently \($0)" } ?? "Automatic",
                badge: "Default"
            )
            ForEach(primaryGPT) { entry in
                let choice = ModelChoice(backend: .codex, model: entry.model.model)
                let badge = ModelTierBadge.badge(backend: "codex", id: entry.model.model, name: entry.name, isDefault: entry.model.isDefault)
                modelCard(choice, title: entry.name, detail: entry.model.isDefault ? "Codex's default" : "", badge: badge)
            }
        }

        let proxied = shown.filter(\.isClaude)
        if !proxied.isEmpty {
            heading("Claude via proxy")
            LazyVGrid(columns: gridColumns, spacing: 7) {
                ForEach(proxied) { entry in
                    let choice = ModelChoice(backend: .codex, model: entry.model.model)
                    modelCard(choice, title: entry.name, detail: "via Codex proxy", badge: "Proxy")
                }
            }
        }

        let more = CodexModelCatalog.entries(codexModels.map { var m = $0; m.hidden = false; return m })
            .filter { entry in !shown.contains { $0.id == entry.id } }
        if !more.isEmpty {
            DisclosureGroup("More Codex models (\(more.count))", isExpanded: $showHidden) {
                LazyVGrid(columns: gridColumns, spacing: 7) {
                    ForEach(more) { entry in
                        let choice = ModelChoice(backend: .codex, model: entry.model.model)
                        let badge = ModelTierBadge.badge(backend: "codex", id: entry.model.model, name: entry.name)
                        modelCard(choice, title: entry.name, detail: "", badge: badge)
                    }
                }
                .padding(.top, 6)
            }
            .font(.caption.weight(.medium)).foregroundStyle(.secondary)
            .padding(.horizontal, 2).padding(.top, 2)
        }
    }

    @ViewBuilder
    private var geminiGrid: some View {
        if GeminiACPProcess.locateBinary() == nil {
            Text("Install Antigravity CLI (`agy`) to use Gemini: antigravity.google/cli")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 2)
        }
        LazyVGrid(columns: gridColumns, spacing: 7) {
            ForEach(GeminiModels.shared.models) { m in
                let choice = ModelChoice(backend: .gemini, model: m.id)
                let isDef = m.id == GeminiModels.shared.defaultModel
                let badge = ModelTierBadge.badge(backend: "gemini", id: m.id, name: m.name)
                modelCard(choice, title: m.name, detail: isDef ? "agy's default" : "", badge: badge)
            }
        }
    }

    private func modelCard(_ choice: ModelChoice, title: String, detail: String, badge: String?) -> some View {
        let selected = choice == current && session.record.openModel == nil && session.record.bedrockModel == nil
        let other = choice.backend != active
        let note = other ? "Switches to \(choice.backend.label)" : detail
        let color = selected ? activeAccent : readerStyle.color(for: choice.backend)
        let cardKey = "\(choice.backend.rawValue)|\(choice.model ?? "")"
        let pinned = QuickModelFavorites.isPinned(backend: choice.backend.rawValue, model: choice.model ?? "", in: favorites)
        let hovering = hoveredCardKey == cardKey
        let isLocked = locked(choice)

        return ZStack(alignment: .topTrailing) {
            Button { pick(choice) } label: {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 4) {
                        Text(title)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Spacer(minLength: 16)
                    }

                    HStack(spacing: 5) {
                        if let badge {
                            Text(badge)
                                .font(.system(size: 9.5, weight: .medium))
                                .foregroundStyle(selected ? color : .secondary)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1.5)
                                .background(
                                    Capsule().fill(selected ? color.opacity(0.18) : Color.primary.opacity(0.07))
                                )
                        }
                        if !note.isEmpty {
                            Text(note)
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 0)
                    }
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, minHeight: 50, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 9)
                        .fill(selected ? color.opacity(0.15) : Color.primary.opacity(hovering ? 0.075 : 0.04))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 9)
                        .strokeBorder(selected ? color.opacity(0.85) : Color.primary.opacity(hovering ? 0.16 : 0.08), lineWidth: selected ? 1.3 : 0.8)
                )
                .contentShape(RoundedRectangle(cornerRadius: 9))
            }
            .buttonStyle(.plain)
            .disabled(isLocked)
            .opacity(isLocked ? 0.45 : 1)

            // Pin / unpin star in the top-right corner of the card.
            if pinned || hovering {
                Button { togglePin(choice, displayName: title) } label: {
                    Image(systemName: pinned ? "star.fill" : "star")
                        .font(.system(size: 10))
                        .foregroundStyle(pinned ? Color.orange : Color.secondary)
                        .padding(6)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(pinned ? "Remove from Quick Switch" : "Pin to Quick Switch")
            } else if selected {
                Image(systemName: "checkmark")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(color)
                    .padding(7)
            }
        }
        .onHover { hoveredCardKey = $0 ? cardKey : (hoveredCardKey == cardKey ? nil : hoveredCardKey) }
        .contextMenu {
            Button(pinned ? "Remove from Quick Switch" : "Pin to Quick Switch") {
                togglePin(choice, displayName: title)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title + (selected ? ", current" : ""))
    }

    // MARK: - Amazon Bedrock

    @ViewBuilder
    private var bedrockGrid: some View {
        let catalog = BedrockModels.shared
        Text("Amazon Bedrock (\(BedrockModels.region) \u{00B7} profile \(BedrockModels.profile)).")
            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 2)
        if let err = catalog.lastError, !catalog.loadedLive {
            Text(err).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 2)
        }
        let chosen = session.record.bedrockModel
        let featured = catalog.models.filter { $0.recommended || $0.id == chosen }
        let claudeModels = featured.filter(\.isClaude)
        let otherModels = featured.filter { !$0.isClaude }
        if !claudeModels.isEmpty {
            heading("Claude on Bedrock")
            LazyVGrid(columns: gridColumns, spacing: 7) {
                ForEach(claudeModels) { model in bedrockCard(model) }
            }
        }
        if !otherModels.isEmpty {
            heading("Amazon, Meta & other Bedrock models")
            LazyVGrid(columns: gridColumns, spacing: 7) {
                ForEach(otherModels) { model in bedrockCard(model) }
            }
        }
        let more = catalog.models.filter { m in !featured.contains(where: { $0.id == m.id }) }
        if !more.isEmpty {
            DisclosureGroup("More Bedrock models (\(more.count))", isExpanded: $showHidden) {
                LazyVGrid(columns: gridColumns, spacing: 7) {
                    ForEach(more) { model in bedrockCard(model) }
                }
                .padding(.top, 6)
            }
            .font(.caption.weight(.medium)).foregroundStyle(.secondary)
            .padding(.horizontal, 2).padding(.top, 2)
        }
    }

    private func bedrockCard(_ model: BedrockModel) -> some View {
        let selected = session.record.bedrockModel == model.id
        let isLocked = session.isRunning && active != .claude
        let color = readerStyle.bedrockColor
        let detail = model.isClaude ? "\(model.provider) \u{00B7} native"
            : model.supportsImages ? "\(model.provider) \u{00B7} Converse" : "\(model.provider) \u{00B7} text-only"
        let badge = ModelTierBadge.badge(backend: "bedrock", id: model.id, name: model.name)

        return Button {
            guard !isLocked else { return }
            session.setBedrockModel(model.id)
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 4) {
                    Text(model.name)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    if selected {
                        Image(systemName: "checkmark")
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundStyle(color)
                    }
                }
                HStack(spacing: 5) {
                    if let badge {
                        Text(badge)
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(selected ? color : .secondary)
                            .padding(.horizontal, 5).padding(.vertical, 1.5)
                            .background(Capsule().fill(selected ? color.opacity(0.18) : Color.primary.opacity(0.07)))
                    }
                    Text(detail)
                        .font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
                    Spacer(minLength: 0)
                }
            }
            .padding(.horizontal, 9).padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: 50, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 9).fill(selected ? color.opacity(0.15) : Color.primary.opacity(0.04)))
            .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(selected ? color.opacity(0.85) : Color.primary.opacity(0.08), lineWidth: selected ? 1.3 : 0.8))
            .contentShape(RoundedRectangle(cornerRadius: 9))
        }
        .buttonStyle(.plain)
        .disabled(isLocked)
        .opacity(isLocked ? 0.45 : 1)
        .accessibilityLabel(model.name + (selected ? ", current" : ""))
    }

    // MARK: - Shelby-PC

    @ViewBuilder
    private var openModelGrid: some View {
        let pc = PCModels.shared
        Text("Run on \(RemoteMachine.pc.name)'s graphics card, by \(active == .claude ? "Claude Code" : "Codex").")
            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 2)
        if pc.models.isEmpty {
            Text(pc.reachable == false ? "\(RemoteMachine.pc.name) isn't reachable right now." : "Checking \(RemoteMachine.pc.name)\u{2026}")
                .font(.callout).foregroundStyle(.secondary).padding(.horizontal, 2).padding(.vertical, 6)
        } else {
            LazyVGrid(columns: gridColumns, spacing: 7) {
                ForEach(pc.models, id: \.self) { model in
                    let selected = session.record.openModel == model
                    let color = ReaderStyle.pcColor
                    let isRec = model == PCModels.recommended
                    Button { session.setOpenModel(model) } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 4) {
                                Text(model)
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Spacer(minLength: 0)
                                if selected {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 9.5, weight: .bold))
                                        .foregroundStyle(color)
                                }
                            }
                            HStack(spacing: 5) {
                                Text(isRec ? "Fastest" : "Local")
                                    .font(.system(size: 9.5, weight: .medium))
                                    .foregroundStyle(selected ? color : .secondary)
                                    .padding(.horizontal, 5).padding(.vertical, 1.5)
                                    .background(Capsule().fill(selected ? color.opacity(0.18) : Color.primary.opacity(0.07)))
                                Text(isRec ? "Fits GPU fully" : RemoteMachine.pc.name)
                                    .font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
                                Spacer(minLength: 0)
                            }
                        }
                        .padding(.horizontal, 9).padding(.vertical, 8)
                        .frame(maxWidth: .infinity, minHeight: 50, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 9).fill(selected ? color.opacity(0.15) : Color.primary.opacity(0.04)))
                        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(selected ? color.opacity(0.85) : Color.primary.opacity(0.08), lineWidth: selected ? 1.3 : 0.8))
                        .contentShape(RoundedRectangle(cornerRadius: 9))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(model + (selected ? ", current" : ""))
                }
            }
        }
    }

    // MARK: - Segmented Effort Bar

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
            Text("This model has no effort setting.").font(.caption).foregroundStyle(.secondary)
        } else {
            let currentEffort = ModelSelection.effort(session)
            let activeStop = stops.contains(currentEffort) ? currentEffort : ""
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("EFFORT")
                        .font(.system(size: 10, weight: .semibold))
                        .tracking(0.6)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(name(activeStop))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(activeAccent)
                }
                HStack(spacing: 3) {
                    ForEach(stops, id: \.self) { stop in
                        let isSelected = stop == activeStop
                        Button { selection.setEffort(stop, for: session) } label: {
                            Text(ModelTierBadge.shortEffort(stop))
                                .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                                .foregroundStyle(isSelected ? .primary : .secondary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 5)
                                .background(
                                    RoundedRectangle(cornerRadius: 6)
                                        .fill(isSelected ? activeAccent.opacity(0.22) : .clear)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6)
                                        .strokeBorder(isSelected ? activeAccent.opacity(0.8) : .clear, lineWidth: 1)
                                )
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Effort: \(name(stop))")
                    }
                }
                .padding(2.5)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.055)))
            }
        }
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
                Button { session.setFastMode(!session.fastMode) } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "bolt.fill")
                            .font(.system(size: 10.5))
                            .foregroundStyle(session.fastMode ? Color.orange : Color.secondary)
                        Text(session.fastMode ? "Fast On" : "Fast")
                            .font(.system(size: 11, weight: session.fastMode ? .semibold : .medium))
                            .foregroundStyle(session.fastMode ? .primary : .secondary)
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(
                        Capsule().fill(session.fastMode ? Color.orange.opacity(0.18) : Color.primary.opacity(0.06))
                    )
                    .overlay(
                        Capsule().strokeBorder(session.fastMode ? Color.orange.opacity(0.75) : Color.primary.opacity(0.1), lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
                .help(session.fastModeNote)
                .accessibilityLabel("Fast mode, \(session.fastMode ? "on" : "off")")
            }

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
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(
                Capsule().fill(mode.isUnrestricted ? Color.orange.opacity(0.14) : Color.primary.opacity(0.06))
            )
            .overlay(
                Capsule().strokeBorder(mode.isUnrestricted ? Color.orange.opacity(0.65) : Color.primary.opacity(0.1), lineWidth: 1)
            )
            .help("Permissions: \(mode.title) — \(mode.detail)")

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
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(Capsule().fill(onPC ? Color.cyan.opacity(0.15) : Color.primary.opacity(0.06)))
                .overlay(Capsule().strokeBorder(onPC ? Color.cyan.opacity(0.6) : Color.primary.opacity(0.1), lineWidth: 1))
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
