import Observation
import SwiftUI

/// A directory entry is never a conversation or a draft. Different Macs can
/// intentionally have identical IDs, even for their permanent agent chats.
struct ThreadListing: Codable, Identifiable, Equatable {
    struct ID: Hashable {
        let computer: String
        let chat: UUID
    }
    let computer: String
    let label: String
    let chat: UUID
    let title: String
    let backend: String
    let date: Date
    let running: Bool
    let waiting: Bool
    var category: UUID? = nil
    var tags: [String]? = nil
    /// Non-nil when this peer thread is an Agent's main conversation (excluded from Chats sidebar).
    var agentID: UUID? = nil
    /// Nil until the other Mac says (an older service, or a list saved before this).
    var place: ThreadPlace? = nil
    var isIndependentChat: Bool { agentID == nil && place?.chat == true }
    var id: ID { ID(computer: computer, chat: chat) }

    static func sorted(_ lists: [[Self]], matching query: String) -> [Self] {
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        var seen = Set<ID>()
        return lists.flatMap { $0 }.filter { row in
            guard seen.insert(row.id).inserted else { return false }
            if words.isEmpty { return true }
            let searchable = [row.title, row.backend, row.label].joined(separator: " ")
            return words.allSatisfy { searchable.localizedStandardContains($0) }
        }.sorted {
            if $0.date != $1.date { return $0.date > $1.date }
            if $0.label != $1.label { return $0.label < $1.label }
            if $0.computer != $1.computer { return $0.computer < $1.computer }
            return $0.chat.uuidString < $1.chat.uuidString
        }
    }
}

/// Optional user-chosen nicknames for connected computers (presentation only;
/// routing and icon preferences keep using the stable computer key).
@MainActor
@Observable
final class ComputerNames {
    static let shared = ComputerNames()
    private static let prefix = "chatMachineNickname."
    private var revision = 0

    private var defaults: UserDefaults {
        if let suite = ProcessInfo.processInfo.environment["CHATTERBOX_PREFERENCES_SUITE"],
           let custom = UserDefaults(suiteName: suite) {
            return custom
        }
        return .standard
    }

    func nickname(for key: String) -> String {
        _ = revision
        return defaults.string(forKey: Self.prefix + key) ?? ""
    }

    func displayName(for key: String, fallback: String) -> String {
        let custom = nickname(for: key).trimmingCharacters(in: .whitespacesAndNewlines)
        return custom.isEmpty ? fallback : custom
    }

    func setNickname(_ value: String, for key: String) {
        if value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            defaults.removeObject(forKey: Self.prefix + key)
        } else {
            defaults.set(value, forKey: Self.prefix + key)
        }
        revision &+= 1
    }

    func clear(for key: String) {
        defaults.removeObject(forKey: Self.prefix + key)
        revision &+= 1
    }

    func binding(for key: String) -> Binding<String> {
        Binding(
            get: { self.nickname(for: key) },
            set: { self.setNickname($0, for: key) }
        )
    }
}

#if os(macOS)
/// Shared machine filter across the Mac toolbar, Activity, and Chats sidebars.
/// Empty string means "All machines" (both Macs shown together in the same interface).
@MainActor
@Observable
final class MacMachineFilter {
    static let shared = MacMachineFilter()
    static let key = "macComputerFilter"
    static let allMachines = ""
    static let computers = ["MacBook", "Mac Studio"]

    private var defaults: UserDefaults {
        if let suite = ProcessInfo.processInfo.environment["CHATTERBOX_PREFERENCES_SUITE"],
           let custom = UserDefaults(suiteName: suite) {
            return custom
        }
        return .standard
    }

    var selected: String {
        didSet {
            let normalized = Self.computers.contains(selected) ? selected : Self.allMachines
            if selected != normalized {
                selected = normalized
                return
            }
            if normalized.isEmpty {
                defaults.removeObject(forKey: Self.key)
            } else {
                defaults.set(normalized, forKey: Self.key)
            }
        }
    }

    init() {
        let defaults: UserDefaults
        if let suite = ProcessInfo.processInfo.environment["CHATTERBOX_PREFERENCES_SUITE"],
           let custom = UserDefaults(suiteName: suite) {
            defaults = custom
        } else {
            defaults = .standard
        }
        let saved = defaults.string(forKey: Self.key) ?? Self.allMachines
        self.selected = Self.computers.contains(saved) ? saved : Self.allMachines
    }

    var isAll: Bool { selected.isEmpty }
    var showsLocal: Bool { selected != Flavor.otherComputer }
    var showsPeer: Bool { Flavor.studioConfigured && selected != Flavor.localComputer }

    var displayLabel: String {
        if selected.isEmpty { return "All machines" }
        return ComputerNames.shared.displayName(for: selected, fallback: selected)
    }

    var binding: Binding<String> {
        Binding(get: { self.selected }, set: { self.selected = $0 })
    }
}
#endif

/// The symbol is presentation only. Routing always uses the computer and chat IDs.
enum ComputerSymbols {
    static let choices = [
        ("laptopcomputer", "Laptop"), ("macstudio", "Mac Studio"), ("macmini", "Mac mini"),
        ("desktopcomputer", "Desktop"), ("display", "Display"), ("server.rack", "Server"),
        ("house.fill", "Home"), ("building.2.fill", "Office"), ("briefcase.fill", "Work"),
        ("bolt.fill", "Bolt"), ("star.fill", "Star"), ("moon.fill", "Moon")
    ]

    static func standard(_ name: String) -> String {
        name.localizedCaseInsensitiveContains("Studio") ? "macstudio" : "laptopcomputer"
    }
}

struct ComputerIcon: View {
    let key: String
    let displayName: String?
    @AppStorage private var symbol: String

    init(_ key: String, displayName: String? = nil) {
        self.key = key
        self.displayName = displayName
        _symbol = AppStorage(wrappedValue: ComputerSymbols.standard(key), "chatMachineIcon." + key)
    }

    private var shownName: String {
        displayName ?? ComputerNames.shared.displayName(for: key, fallback: key)
    }

    var body: some View {
        Image(systemName: symbol)
            .font(.caption.weight(.medium)).foregroundStyle(.secondary)
            .accessibilityLabel(shownName).help(shownName)
    }
}

struct ComputerIconPicker: View {
    let key: String
    let displayName: String?
    @AppStorage private var symbol: String

    init(_ key: String, displayName: String? = nil) {
        self.key = key
        self.displayName = displayName
        _symbol = AppStorage(wrappedValue: ComputerSymbols.standard(key), "chatMachineIcon." + key)
    }

    private var shownName: String {
        displayName ?? ComputerNames.shared.displayName(for: key, fallback: key)
    }

    var body: some View {
        Picker(selection: $symbol) {
            ForEach(ComputerSymbols.choices, id: \.0) { choice in
                Label(choice.1, systemImage: choice.0).tag(choice.0)
            }
        } label: {
            Label(shownName, systemImage: symbol)
        }
        .pickerStyle(.menu)
        #if os(iOS)
        .accessibilityValue(ComputerSymbols.choices.first { $0.0 == symbol }?.1 ?? symbol)
        #endif
        .accessibilityIdentifier("chat-machine-icon-" + key)
    }
}

struct ComputerNicknameField: View {
    let storageKey: String
    let fallbackName: String
    let identifierKey: String

    init(storageKey: String, fallbackName: String, identifierKey: String? = nil) {
        self.storageKey = storageKey
        self.fallbackName = fallbackName
        self.identifierKey = identifierKey ?? fallbackName
    }

    private var names: ComputerNames { .shared }

    var body: some View {
        HStack(spacing: 8) {
            TextField(fallbackName, text: names.binding(for: storageKey))
                #if os(iOS)
                .textInputAutocapitalization(.words)
                #endif
                .accessibilityIdentifier("chat-machine-nickname-" + identifierKey)
            if !names.nickname(for: storageKey).isEmpty {
                Button {
                    names.clear(for: storageKey)
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Reset \(fallbackName) nickname")
            }
        }
    }
}
