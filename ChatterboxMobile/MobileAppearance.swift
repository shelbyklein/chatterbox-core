import SwiftUI

/// The phone's own look: light or dark, and each agent's color (the same choices as the Mac's
/// Settings → Appearance). Kept on this device.
enum MobileAppearance {
    enum KeyboardButtonPosition: String {
        case left, right, none

        func isLeading(in direction: LayoutDirection) -> Bool {
            self == (direction == .leftToRight ? .left : .right)
        }
    }

    static let keyboardButtonKey = "mobileHideKeyboardButtonPosition"
    static let schemeKey = "mobileThemeScheme"          // system | light | dark
    static let claudeKey = "readerClaudeColor"
    static let codexKey = "readerCodexColor"
    static let geminiKey = "readerGeminiColor"
    static let bedrockKey = "readerBedrockColor"
    static let queuedKey = "readerQueuedColor"

    static var claudeColor: String { AppPreferences.defaults.string(forKey: claudeKey) ?? ReaderStyle.claudeDefault }
    static var codexColor: String { AppPreferences.defaults.string(forKey: codexKey) ?? ReaderStyle.codexDefault }
    static var geminiColor: String { AppPreferences.defaults.string(forKey: geminiKey) ?? ReaderStyle.geminiDefault }
    static var bedrockColor: String { AppPreferences.defaults.string(forKey: bedrockKey) ?? ReaderStyle.bedrockDefault }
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
    @State private var scheme = AppPreferences.defaults.string(forKey: MobileAppearance.schemeKey) ?? "system"
    @State private var claude = MobileAppearance.claudeColor
    @State private var codex = MobileAppearance.codexColor
    @State private var gemini = MobileAppearance.geminiColor
    @State private var bedrock = MobileAppearance.bedrockColor
    @State private var queued = MobileAppearance.queuedColor
    /// Pushed inside Settings: no stack or Cancel/Done of its own; each choice is kept as made.
    var embedded = false

    var body: some View {
        if embedded {
            form
                .onChange(of: scheme) { save() }
                .onChange(of: claude) { save() }
                .onChange(of: codex) { save() }
                .onChange(of: gemini) { save() }
                .onChange(of: bedrock) { save() }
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
                Section("Claude") { swatches($claude, icon: "AgentClaude") }
                Section("Codex") { swatches($codex, icon: "AgentCodex") }
                Section("Gemini") { swatches($gemini, icon: "AgentGemini") }
                Section("Bedrock") { swatches($bedrock, systemImage: "cloud.fill") }
                Section("Queued Messages") { swatches($queued, systemImage: "clock") }
                Section {
                    Button("Restore Defaults") {
                        scheme = "system"
                        claude = ReaderStyle.claudeDefault
                        codex = ReaderStyle.codexDefault
                        gemini = ReaderStyle.geminiDefault
                        bedrock = ReaderStyle.bedrockDefault
                        queued = ReaderStyle.queuedDefault
                    }
                } footer: {
                    Text("Agent colors mark each agent's messages, icons and presets. Queued Messages colors the queued tray and card pills. These settings are kept on this \(UIDevice.current.model).")
                }
            }
            .navigationTitle("Appearance")
            .navigationBarTitleDisplayMode(.inline)
    }

    private func swatches(_ selection: Binding<String>, icon: String? = nil, systemImage: String? = nil) -> some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 5), spacing: 12) {
            ForEach(ReaderStyle.bubbleColors, id: \.id) { option in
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
                .accessibilityLabel(option.label)
                .accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
            }
        }
        .padding(.vertical, 6)
    }

    private func save() {
        let defaults = AppPreferences.defaults
        defaults.set(scheme, forKey: MobileAppearance.schemeKey)
        defaults.set(claude, forKey: MobileAppearance.claudeKey)
        defaults.set(codex, forKey: MobileAppearance.codexKey)
        defaults.set(gemini, forKey: MobileAppearance.geminiKey)
        defaults.set(bedrock, forKey: MobileAppearance.bedrockKey)
        defaults.set(queued, forKey: MobileAppearance.queuedKey)
    }
}
