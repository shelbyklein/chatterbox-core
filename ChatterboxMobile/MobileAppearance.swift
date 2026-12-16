import SwiftUI

/// One palette across paired hosts. Keep edits locally through offline periods
/// and observe it in the views that draw model colors without rebuilding the tabs.
@Observable
final class MobileModelColors {
    static let shared = MobileModelColors(defaults: AppPreferences.defaults)
    private let defaults: UserDefaults
    private let key = "syncedModelColors.v1"
    private(set) var palette: Companion.ModelColors

    init(defaults: UserDefaults) {
        self.defaults = defaults
        if let bytes = defaults.data(forKey: key),
           let saved = try? Companion.decoder.decode(Companion.ModelColors.self, from: bytes), saved.isValid {
            palette = saved
        } else {
            palette = .initial(defaults, desktop: false)
        }
    }

    func choose(_ changes: [String: String]) {
        var edited = palette
        edited.edit(changes)
        accept(edited)
    }

    func accept(_ colors: Companion.ModelColors) {
        let merged = palette.merging(colors)
        guard merged != palette, let data = try? Companion.encoder.encode(merged) else { return }
        defaults.set(data, forKey: key)
        merged.display(in: defaults)
        palette = merged
    }
}

/// The theme and queued-message color stay local to this device.
enum MobileAppearance {
    enum KeyboardButtonPosition: String {
        case left, right, none

        func isLeading(in direction: LayoutDirection) -> Bool {
            self == (direction == .leftToRight ? .left : .right)
        }
    }

    static let keyboardButtonKey = "mobileHideKeyboardButtonPosition"
    static let schemeKey = "mobileThemeScheme"          // system | light | dark
    static let queuedKey = "readerQueuedColor"

    static var claudeColor: String { MobileModelColors.shared.palette.value("claude") }
    static var codexColor: String { MobileModelColors.shared.palette.value("codex") }
    static var geminiColor: String { MobileModelColors.shared.palette.value("gemini") }
    static var bedrockColor: String { MobileModelColors.shared.palette.value("bedrock") }
    static var queuedColor: String { AppPreferences.defaults.string(forKey: queuedKey) ?? ReaderStyle.queuedDefault }
    static var queuedTint: Color { ReaderStyle.bubbleColor(queuedColor) }

    /// The color you picked for an agent, or nil for its built-in one.
    static func chosen(for backend: String) -> Color? {
        let (id, builtIn): (String, String) = switch backend {
        case "codex": (codexColor, ReaderStyle.codexDefault)
        case "gemini": (geminiColor, ReaderStyle.geminiDefault)
        case "bedrock": (bedrockColor, ReaderStyle.bedrockDefault)
        default: (claudeColor, ReaderStyle.claudeDefault)
        }
        return id == builtIn ? nil : ReaderStyle.bubbleColor(id)
    }

    static func colorScheme(_ id: String) -> ColorScheme? { id == "light" ? .light : id == "dark" ? .dark : nil }
}

/// Appearance, from the chat list's menu. Changes apply when you tap Done.
struct MobileAppearanceSettings: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(MobileStore.self) private var store
    @State private var pending: [String:String] = [:]
    @State private var scheme = AppPreferences.defaults.string(forKey: MobileAppearance.schemeKey) ?? "system"
    @State private var queued = MobileAppearance.queuedColor
    /// Pushed inside Settings: no stack or Cancel/Done of its own; each choice is kept as made.
    var embedded = false

    var body: some View {
        if embedded {
            form
                .onChange(of: scheme) { save() }
                .onChange(of: queued) { save() }
        } else {
            NavigationStack {
                form
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                        ToolbarItem(placement: .confirmationAction) { Button("Done") { save(); dismiss() } }
                    }
            }
            .preferredColorScheme(MobileAppearance.colorScheme(scheme))
        }
    }

    private var form: some View {
            Form {
                Section("Theme") {
                    Picker("Theme", selection: $scheme) {
                        Text("System").tag("system")
                        Text("Light").tag("light")
                        Text("Dark").tag("dark")
                    }
                    .pickerStyle(.segmented)
                }
                Section("Claude") { swatches(model("claude"), provider: "claude", icon: "AgentClaude") }
                Section("Codex") { swatches(model("codex"), provider: "codex", icon: "AgentCodex") }
                Section("Gemini") { swatches(model("gemini"), provider: "gemini", icon: "AgentGemini") }
                Section("Bedrock") { swatches(model("bedrock"), provider: "bedrock", systemImage: "cloud.fill") }
                Section("Queued Messages") { swatches($queued, systemImage: "clock") }
                Section {
                    Button("Restore Defaults") {
                        choose(Companion.ModelColors.builtIn)
                        scheme = "system"
                        queued = ReaderStyle.queuedDefault
                    }
                } footer: {
                    Text("Model colors sync across paired devices. Theme and queued message color stay on this device.")
                }
            }
            .navigationTitle("Appearance")
            .navigationBarTitleDisplayMode(.inline)
    }

    private func swatches(_ selection: Binding<String>, provider: String = "queued", icon: String? = nil, systemImage: String? = nil) -> some View {
        var options = ReaderStyle.bubbleColors
        let picked = selection.wrappedValue
        if picked.hasPrefix("#"), Companion.ModelColors.valid(picked), !options.contains(where: { $0.id == picked }) {
            options.append((picked, "Custom", ReaderStyle.bubbleColor(picked)))
        }
        return LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 5), spacing: 12) {
            ForEach(options, id: \.id) { option in
                let on = selection.wrappedValue == option.id
                Button { selection.wrappedValue = option.id } label: {
                    VStack(spacing: 4) {
                        ZStack {
                            Circle().fill(option.color).frame(width: 36, height: 36)
                            if let systemImage {
                                Image(systemName: systemImage).font(.system(size: 15, weight: .medium)).foregroundStyle(.white)
                            } else if let icon {
                                Image(icon).resizable().scaledToFit().frame(width: 16, height: 16).foregroundStyle(.white)
                            }
                        }
                        .overlay(Circle().strokeBorder(on ? Color.primary : .clear, lineWidth: 2).padding(-4))
                        Text(option.label).font(.caption2).foregroundStyle(on ? .primary : .secondary).lineLimit(1)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("appearance-" + provider + "-" + option.id)
                .accessibilityLabel(option.label)
                .accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
            }
        }
        .padding(.vertical, 6)
    }

    private func model(_ name: String) -> Binding<String> {
        Binding(get: { pending[name] ?? MobileModelColors.shared.palette.value(name) },
                set: { choose([name: $0]) })
    }

    private func choose(_ values: [String:String]) {
        if embedded { store.setModelColors(values) }
        else { pending.merge(values) { _, new in new } }
    }

    private func save() {
        if !pending.isEmpty { store.setModelColors(pending) }
        let defaults = AppPreferences.defaults
        defaults.set(scheme, forKey: MobileAppearance.schemeKey)
        defaults.set(queued, forKey: MobileAppearance.queuedKey)
    }
}
