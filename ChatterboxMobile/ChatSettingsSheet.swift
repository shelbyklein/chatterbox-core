import SwiftUI

/// A chat's agent, model, effort, mode, and quick-switch favorites, as on the Mac.
/// Each change applies right away, even mid-reply.
struct ChatSettingsSheet: View {
    let options: Companion.ChatOptions
    let apply: (Companion.SettingsRequest) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ChatSettingsForm(options: options, apply: apply)
                .navigationTitle("Model & Settings")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}

func mobileProviderColor(_ provider: String) -> Color {
    switch provider {
    case "codex":
        return MobileAppearance.chosen(for: "codex") ?? ReaderStyle.bubbleColor(ReaderStyle.codexDefault)
    case "gemini":
        return MobileAppearance.chosen(for: "gemini") ?? ReaderStyle.bubbleColor(ReaderStyle.geminiDefault)
    case "bedrock":
        return MobileAppearance.chosen(for: "bedrock") ?? ReaderStyle.bubbleColor(ReaderStyle.bedrockDefault)
    case "open":
        return Color.cyan
    default:
        return MobileAppearance.chosen(for: "claude") ?? ReaderStyle.bubbleColor(ReaderStyle.claudeDefault)
    }
}

/// The settings themselves, for a chat (Chat Settings) or one about to start (New Chat);
/// `leading` goes above them (New Chat's "Start in").
struct ChatSettingsForm<Leading: View>: View {
    let options: Companion.ChatOptions
    let apply: (Companion.SettingsRequest) -> Void
    @ViewBuilder var leading: () -> Leading

    /// Which provider's models the grid lists ("claude", "codex", "gemini", "bedrock", or "open").
    @State private var browsing: String?
    private var isCodex: Bool { options.backend == "codex" }
    /// The model in use among its agent's (Gemini's and Bedrock's too), for its effort levels.
    private var currentModel: Companion.ModelOption? { options.currentModel }
    private var activeAccent: Color { mobileProviderColor(CompactModelPicker.provider(options)) }

    var body: some View {
        Form {
            leading()
            Section {
                CompactModelPicker(options: options, browsing: $browsing, apply: apply)
            } footer: {
                if CompactModelPicker.shownProvider(options, browsing) == "open" {
                    Text("Run by \(isCodex ? "Codex" : "Claude Code") on the PC's graphics card, at medium effort.")
                } else if CompactModelPicker.shownProvider(options, browsing) == "bedrock" {
                    Text("Runs on Amazon Bedrock using your Mac's AWS CLI credentials.")
                }
            }

            if options.openModel == nil, let efforts = currentModel?.efforts, !efforts.isEmpty {
                Section {
                    SegmentedEffortBar(
                        efforts: efforts,
                        effort: options.effort,
                        defaultEffort: currentModel?.defaultEffort,
                        accent: activeAccent
                    ) {
                        apply(.init(effort: $0))
                    }
                    .id(options.model)

                    if let fast = options.fastMode {
                        FastModeCompactRow(isOn: fast) {
                            apply(.init(fastMode: $0))
                        }
                    }
                } footer: {
                    if options.fastMode != nil {
                        Text(isCodex ? "Fast mode gives faster replies with higher usage. Applies to the next reply; availability depends on your model and plan." : "Requires usage credits and account support; billed outside your subscription allowance. Applies after the current reply.")
                    }
                }
            }

            if !options.modes.isEmpty {
                Section {
                    PermissionsRow(modes: options.modes, selected: options.mode, accent: activeAccent) {
                        apply(.init(mode: $0))
                    }
                } footer: {
                    // The risky choice says what it means, only once it's chosen.
                    if options.modes.first(where: { $0.id == options.mode })?.isUnrestricted == true {
                        Label("Runs commands and changes files without asking you first.", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(Color.attention)
                            .accessibilityIdentifier("permissions-caution")
                    }
                }
            }
        }
    }
}

/// Concept A model picker for iPhone/Duo: 1-tap Quick Switch favorites, compact colored provider rail,
/// and 2-column directly tappable model grid. Chat Settings, New Chat, and Desk start all use it.
struct CompactModelPicker: View {
    let options: Companion.ChatOptions
    /// Which provider's models the grid lists; nil: the one in use.
    @Binding var browsing: String?
    let apply: (Companion.SettingsRequest) -> Void

    var quickSwitchOnly = false
    @State private var replacement: QuickModelFavorite?
    @State private var favorites: [QuickModelFavorite] = QuickModelFavorites.load()
    private let gridColumns = [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)]

    /// The provider in use: Bedrock, an open model, or the agent's.
    static func provider(_ options: Companion.ChatOptions) -> String {
        if options.bedrockModel != nil { return "bedrock" }
        return options.openModel != nil ? "open" : options.backend
    }
    static func shownProvider(_ options: Companion.ChatOptions, _ browsing: String?) -> String { browsing ?? provider(options) }
    static func providerName(_ provider: String) -> String {
        switch provider {
        case "open": "Open models"
        case "bedrock": "Bedrock"
        case "codex": "Codex"
        case "gemini": "Gemini"
        default: "Claude"
        }
    }

    private var provider: String { Self.provider(options) }
    private var shownProvider: String { Self.shownProvider(options, browsing) }
    private var currentID: String { options.bedrockModel ?? options.openModel ?? options.model }
    private var shownModels: [Companion.ModelOption] {
        switch shownProvider {
        case "open": options.openModels ?? []
        case "bedrock": options.bedrockModels ?? []
        default: options.models(for: shownProvider)
        }
    }
    /// The model in use, when the grid lists its provider's.
    private var current: Companion.ModelOption? {
        guard shownProvider == provider else { return nil }
        return shownModels.first { $0.id == currentID }
    }

    private var availableProviders: [String] {
        var list = ["claude", "codex"]
        if options.geminiModels != nil { list.append("gemini") }
        if options.bedrockModels != nil { list.append("bedrock") }
        if options.openModels != nil { list.append("open") }
        return list
    }

    private var visibleFavorites: [QuickModelFavorite] {
        favorites.filter { fav in
            switch fav.backend {
            case "gemini": options.geminiModels != nil
            case "codex": !options.codexModels.isEmpty
            case "claude": !options.claudeModels.isEmpty
            default: true
            }
        }
    }

    private var emptyNote: String {
        switch shownProvider {
        case "open": "No open models: the PC is off or still being checked."
        case "bedrock": "Set up AWS CLI (`aws login --profile bedrock`) on the Mac to use Bedrock."
        case "codex": "Models load once Codex starts on the Mac."
        case "gemini": options.geminiModels == nil ? "Update Chatterbox on the Mac to use Gemini." : "Install Antigravity CLI (agy) on the Mac to use Gemini."
        default: "Models load once Claude Code starts on the Mac."
        }
    }

    private func change(picking model: Companion.ModelOption) -> Companion.SettingsRequest {
        switch shownProvider {
        case "open": .init(openModel: model.id)
        case "bedrock": .init(bedrockModel: model.id)
        case options.backend: .init(model: model.id)
        default: .init(backend: shownProvider, model: model.id)
        }
    }

    private func detail(for model: Companion.ModelOption) -> String {
        shownProvider == "open" || shownProvider == "bedrock" || shownProvider == options.backend ? model.detail
            : "Switches to \(Backend.label(shownProvider))"
    }

    private func resolvedOption(for fav: QuickModelFavorite) -> Companion.ModelOption? {
        let models = options.models(for: fav.backend)
        if let exact = models.first(where: { $0.id.caseInsensitiveCompare(fav.model) == .orderedSame }) {
            return exact
        }
        if fav.backend == "claude", !fav.model.isEmpty {
            let needle = fav.model.lowercased()
            if let match = models.first(where: {
                $0.id.lowercased().contains(needle) || $0.name.lowercased().contains(needle)
            }) {
                return match
            }
        }
        return nil
    }

    private func effectiveEffort(_ fav: QuickModelFavorite) -> String {
        guard let model = resolvedOption(for: fav), !fav.effort.isEmpty else { return fav.effort }
        if model.efforts.contains(fav.effort) { return fav.effort }
        return model.defaultEffort ?? ""
    }

    private func isFavoriteActive(_ fav: QuickModelFavorite) -> Bool {
        guard provider == fav.backend else { return false }
        let targetID = resolvedOption(for: fav)?.id ?? fav.model
        return options.model.caseInsensitiveCompare(targetID) == .orderedSame
            && options.effort.caseInsensitiveCompare(effectiveEffort(fav)) == .orderedSame
    }

    private func applyFavorite(_ fav: QuickModelFavorite) {
        apply(.init(backend: fav.backend, model: resolvedOption(for: fav)?.id ?? fav.model,
                    effort: effectiveEffort(fav)))
        browsing = nil
    }

    private func presets(for model: Companion.ModelOption, backend: String) -> [QuickModelFavorite] {
        favorites.filter { $0.backend == backend && resolvedOption(for: $0)?.id == model.id }
    }

    private func save(_ item: QuickModelFavorite, replacing old: QuickModelFavorite? = nil) {
        if let old, let index = favorites.firstIndex(of: old) {
            favorites[index] = item
        } else if favorites.count < QuickModelFavorites.maxCount {
            favorites.append(item)
        } else {
            replacement = item
            return
        }
        QuickModelFavorites.save(favorites)
    }

    @ViewBuilder private func presetChoices(_ model: Companion.ModelOption, backend: String,
                                            editing old: QuickModelFavorite? = nil) -> some View {
        let saved = presets(for: model, backend: backend)
        let levels = [""] + model.efforts.filter { !$0.isEmpty }
        Section(old == nil ? "Save to Quick Switch" : "Preset effort") {
            ForEach(levels, id: \.self) { level in
                let pinned = saved.contains { effectiveEffort($0) == level }
                let title = model.efforts.isEmpty ? model.name : level.isEmpty ? "Default" : ChatSettingsLabels.effort(level)
                Button {
                    save(.init(backend: backend, model: model.id, effort: level, label: model.name), replacing: old)
                } label: {
                    if pinned { Label(title, systemImage: "checkmark") } else { Text(title) }
                }
                .disabled(pinned)
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !visibleFavorites.isEmpty {
                quickSwitchSection
            }

            if !quickSwitchOnly {
                providerRail

                if shownModels.isEmpty {
                    Text(emptyNote)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 4)
                } else {
                    LazyVGrid(columns: gridColumns, spacing: 8) {
                        ForEach(shownModels) { model in
                            modelCard(model)
                        }
                    }
                }
            }
        }
        .padding(.vertical, 4)
        .onAppear { favorites = QuickModelFavorites.load() }
        .confirmationDialog("Replace a Quick Switch preset", isPresented: Binding(
            get: { replacement != nil }, set: { if !$0 { replacement = nil } }
        ), titleVisibility: .visible, presenting: replacement) { item in
            ForEach(favorites) { existing in
                Button(existing.label + " · " + ModelTierBadge.shortEffort(existing.effort)) {
                    save(item, replacing: existing)
                }
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    // MARK: - Quick Switch

    private var quickSwitchSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("QUICK SWITCH")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if favorites != QuickModelFavorites.defaults {
                    Button("Reset") {
                        favorites = QuickModelFavorites.reset()
                    }
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .buttonStyle(.plain)
                } else {
                    Text("1-tap")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }

            LazyVGrid(columns: gridColumns, spacing: 7) {
                ForEach(visibleFavorites) { fav in
                    quickSwitchPill(fav)
                }
            }
        }
    }

    private func quickSwitchPill(_ fav: QuickModelFavorite) -> some View {
        let color = mobileProviderColor(fav.backend)
        let active = isFavoriteActive(fav)
        let model = resolvedOption(for: fav)
        let title = model?.name ?? fav.label
        let effort = effectiveEffort(fav)
        let iconName = (Backend(rawValue: fav.backend) ?? .claude).iconName

        // In a Form a row-level context menu can resolve to the first preset.
        // Give each preset its own menu, with a tap still applying it immediately.
        return Menu {
            if let model, !model.efforts.isEmpty {
                presetChoices(model, backend: fav.backend, editing: fav)
            }
            Button("Remove from Quick Switch", role: .destructive) {
                favorites.removeAll { $0.id == fav.id }
                QuickModelFavorites.save(favorites)
            }
            if favorites != QuickModelFavorites.defaults {
                Button("Reset Quick Switch Defaults") {
                    favorites = QuickModelFavorites.reset()
                }
            }
        } label: {
            HStack(spacing: 6) {
                Image(iconName)
                    .resizable().scaledToFit()
                    .frame(width: 13, height: 13)
                    .foregroundStyle(color)

                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(model?.efforts.isEmpty == true ? Backend.label(fav.backend)
                         : "\(Backend.label(fav.backend)) · \(ModelTierBadge.shortEffort(effort))")
                        .font(.caption2)
                        .foregroundStyle(active ? color : .secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                if active {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(color)
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 10)
                    .fill(active ? color.opacity(0.18) : Color.primary.opacity(0.055))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(active ? color.opacity(0.85) : Color.primary.opacity(0.09), lineWidth: active ? 1.3 : 0.8)
            )
            .contentShape(RoundedRectangle(cornerRadius: 10))
        } primaryAction: {
            applyFavorite(fav)
        }
        .menuIndicator(.hidden)
        .buttonStyle(.plain)
        .accessibilityIdentifier("quick-switch-\(fav.id)")
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    // MARK: - Provider Rail

    private var providerRail: some View {
        HStack(spacing: 3) {
            ForEach(availableProviders, id: \.self) { p in
                let isSelected = shownProvider == p
                let color = mobileProviderColor(p)
                let shortTitle = p == "open" ? "PC" : Self.providerName(p)
                Button {
                    browsing = p == provider ? nil : p
                } label: {
                    HStack(spacing: 4) {
                        providerIcon(p, color: isSelected ? color : .secondary)
                        Text(shortTitle)
                            .font(.caption.weight(isSelected ? .semibold : .medium))
                            .foregroundStyle(isSelected ? .primary : .secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 7)
                    .padding(.horizontal, 4)
                    .background(
                        RoundedRectangle(cornerRadius: 8)
                            .fill(isSelected ? color.opacity(0.18) : .clear)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .strokeBorder(isSelected ? color.opacity(0.65) : .clear, lineWidth: 1)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Self.providerName(p))
            }
        }
        .padding(3)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.06)))
        .accessibilityIdentifier("model-provider")
    }

    @ViewBuilder
    private func providerIcon(_ p: String, color: Color) -> some View {
        switch p {
        case "claude", "codex", "gemini":
            Image((Backend(rawValue: p) ?? .claude).iconName)
                .resizable().scaledToFit()
                .frame(width: 12, height: 12)
                .foregroundStyle(color)
        case "bedrock":
            Image(systemName: "cloud.fill").font(.caption2).foregroundStyle(color)
        default:
            Image(systemName: "desktopcomputer").font(.caption2).foregroundStyle(color)
        }
    }

    // MARK: - Model Grid Card

    private func modelCard(_ model: Companion.ModelOption) -> some View {
        let isSelected = model.id == current?.id
        let color = mobileProviderColor(shownProvider)
        let line = detail(for: model)
        let badge = ModelTierBadge.badge(
            backend: shownProvider,
            id: model.id,
            name: model.name,
            isDefault: model.id.isEmpty || model.id == "default"
        )
        let canPin = shownProvider == "claude" || shownProvider == "codex" || shownProvider == "gemini"
        let pinned = canPin && !presets(for: model, backend: shownProvider).isEmpty

        return ZStack(alignment: .topTrailing) {
            Button {
                apply(change(picking: model))
                browsing = nil
            } label: {
                VStack(alignment: .leading, spacing: 5) {
                    Text(model.name)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .padding(.trailing, 18)

                    HStack(spacing: 5) {
                        if let badge {
                            Text(badge)
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(isSelected ? color : .secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(isSelected ? color.opacity(0.18) : Color.primary.opacity(0.07)))
                        }
                        if !line.isEmpty {
                            Text(line)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 0)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 9)
                .frame(maxWidth: .infinity, minHeight: 58, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 11)
                        .fill(isSelected ? color.opacity(0.16) : Color.primary.opacity(0.045))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 11)
                        .strokeBorder(isSelected ? color.opacity(0.85) : Color.primary.opacity(0.09), lineWidth: isSelected ? 1.4 : 0.8)
                )
                .contentShape(RoundedRectangle(cornerRadius: 11))
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(line.isEmpty ? "Model: \(model.name)" : "Model: \(model.name), \(line)")
            .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
            .accessibilityIdentifier(isSelected ? "model-current" : "model-option-\(model.id)")

            if canPin {
                Menu { presetChoices(model, backend: shownProvider) } label: {
                    Image(systemName: pinned ? "star.fill" : "star")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(pinned ? Color.orange : (isSelected ? color : Color.secondary.opacity(0.55)))
                        .padding(8)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Save \(model.name) to Quick Switch")
                .accessibilityIdentifier("save-preset-\(shownProvider)-\(model.id)")
            } else if isSelected {
                Image(systemName: "checkmark")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(color)
                    .padding(8)
            }
        }
    }
}

extension ChatSettingsForm where Leading == EmptyView {
    init(options: Companion.ChatOptions, apply: @escaping (Companion.SettingsRequest) -> Void) {
        self.init(options: options, apply: apply) { EmptyView() }
    }
}

enum ChatSettingsLabels {
    /// "xhigh" → "Extra High", the way the Mac names them.
    static func effort(_ effort: String) -> String { EffortNames.label(effort) }

    /// The model display name alone (e.g. "GPT-6.3-Astra", "Opus 5.5").
    static func modelName(_ options: Companion.ChatOptions?) -> String? {
        guard let options else { return nil }
        if let bedrock = options.bedrockModel {
            let name = options.bedrockModels?.first(where: { $0.id == bedrock })?.name ?? bedrock
            return "Bedrock \u{00B7} \(name)"
        }
        if let open = options.openModel { return "\(open) \u{00B7} PC" }
        let models = options.models(for: options.backend)
        return models.first(where: { $0.id == options.model })?.name
    }

    /// The active effort level label (e.g. "Extra High"), or nil if the model doesn't use effort.
    static func effortLabel(_ options: Companion.ChatOptions?) -> String? {
        guard let options, options.bedrockModel == nil, options.openModel == nil else { return nil }
        let models = options.models(for: options.backend)
        guard let model = models.first(where: { $0.id == options.model }), !model.efforts.isEmpty else { return nil }
        return options.effort.isEmpty ? model.defaultEffort.map(effort) ?? "Default effort" : effort(options.effort)
    }

    /// The model chip, as the Mac's reads: "Opus 5.5 · Medium". Nil without the options (an
    /// older Mac): its settings line instead.
    static func chip(_ options: Companion.ChatOptions?) -> String? {
        guard let name = modelName(options) else { return nil }
        guard let level = effortLabel(options) else { return name }
        return "\(name) \u{00B7} \(level)"
    }
}

/// Concept A segmented effort bar: 1-tap stops tinted in the active provider's accent color.
private struct SegmentedEffortBar: View {
    let efforts: [String]
    let effort: String
    let defaultEffort: String?
    let accent: Color
    let choose: (String) -> Void

    private var activeValue: String {
        if !effort.isEmpty, efforts.contains(effort) { return effort }
        if let def = defaultEffort, efforts.contains(def) { return def }
        return efforts.first ?? ""
    }

    private var activeLabel: String {
        let name = ChatSettingsLabels.effort(activeValue)
        return effort.isEmpty && activeValue == defaultEffort ? "\(name) (default)" : name
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Effort", systemImage: "gauge.with.dots.needle.50percent")
                Spacer()
                Text(activeLabel)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(accent)
            }

            if efforts.count > 1 {
                HStack(spacing: 4) {
                    ForEach(efforts, id: \.self) { stop in
                        let isSelected = stop == activeValue
                        Button {
                            if stop != effort { choose(stop) }
                        } label: {
                            Text(ModelTierBadge.shortEffort(stop))
                                .font(.caption.weight(isSelected ? .semibold : .medium))
                                .foregroundStyle(isSelected ? .primary : .secondary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.75)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 8)
                                .background(
                                    RoundedRectangle(cornerRadius: 8)
                                        .fill(isSelected ? accent.opacity(0.22) : .clear)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8)
                                        .strokeBorder(isSelected ? accent.opacity(0.85) : .clear, lineWidth: 1.2)
                                )
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Effort: \(ChatSettingsLabels.effort(stop))")
                        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
                    }
                }
                .padding(3)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.06)))
            }
        }
        .padding(.vertical, 4)
    }
}

/// Compact Fast Mode pill toggle row inside the effort/footer section.
private struct FastModeCompactRow: View {
    let isOn: Bool
    let toggle: (Bool) -> Void

    var body: some View {
        Button { toggle(!isOn) } label: {
            HStack(spacing: 10) {
                Image(systemName: "bolt.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(isOn ? Color.orange : Color.secondary)
                Text("Fast mode")
                    .foregroundStyle(.primary)
                Spacer()
                Text(isOn ? "On" : "Off")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(isOn ? Color.orange : .secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(isOn ? Color.orange.opacity(0.18) : Color.primary.opacity(0.07)))
                    .overlay(Capsule().strokeBorder(isOn ? Color.orange.opacity(0.75) : Color.primary.opacity(0.1), lineWidth: 1))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Fast mode, \(isOn ? "on" : "off")")
    }
}

/// The permission modes as one row of icons, titled in its card like Model and Effort
/// (Shelby, 2026-11-20: five full-width rows were a screen's worth). The chosen one is filled
/// in, and its name and what it does show under the row.
private struct PermissionsRow: View {
    let modes: [Companion.ModeOption]
    let selected: String
    let accent: Color
    let choose: (String) -> Void

    var body: some View {
        let current = modes.first { $0.id == selected }
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Permissions", systemImage: "lock.shield")
                Spacer()
                if let current {
                    Text(current.title)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(current.isUnrestricted ? Color.attention : accent)
                }
            }
            if modes.count > 1 {
                HStack(spacing: 0) {
                    ForEach(modes) { mode in
                        let isOn = mode.id == selected
                        let color = mode.isUnrestricted ? Color.attention : accent
                        Button { if !isOn { choose(mode.id) } } label: {
                            Image(systemName: mode.systemImage)
                                .font(.title3.weight(.medium))
                                .foregroundStyle(isOn ? color : (mode.isUnrestricted ? Color.attention : Color.metadata))
                                .frame(width: 48, height: 48)
                                .background(Circle().fill(isOn ? color.opacity(0.18) : Color.primary.opacity(0.06)))
                                .overlay(Circle().strokeBorder(isOn ? color : .clear, lineWidth: 1.5))
                                .frame(maxWidth: .infinity)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(mode.title)
                        .accessibilityHint(mode.detail)
                        .accessibilityAddTraits(isOn ? [.isButton, .isSelected] : .isButton)
                        .accessibilityIdentifier("permission-\(mode.id)")
                    }
                }
            } else if let sole = modes.first {
                HStack(spacing: 8) {
                    Image(systemName: sole.systemImage)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(accent)
                    Text("Locked to \(sole.title.lowercased())")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.05)))
                .accessibilityIdentifier("permission-\(sole.id)")
            }
            if let detail = current?.detail, !detail.isEmpty {
                Text(detail).font(.caption).foregroundStyle(Color.metadata)
            }
        }
        .padding(.vertical, 4)
    }
}
