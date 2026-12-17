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
    let name: String
    @AppStorage private var symbol: String

    init(_ name: String) {
        self.name = name
        _symbol = AppStorage(wrappedValue: ComputerSymbols.standard(name), "chatMachineIcon." + name)
    }

    var body: some View {
        Image(systemName: symbol)
            .font(.caption.weight(.medium)).foregroundStyle(.secondary)
            .accessibilityLabel(name).help(name)
    }
}

struct ComputerIconPicker: View {
    let name: String
    @AppStorage private var symbol: String

    init(_ name: String) {
        self.name = name
        _symbol = AppStorage(wrappedValue: ComputerSymbols.standard(name), "chatMachineIcon." + name)
    }

    var body: some View {
        Picker(selection: $symbol) {
            ForEach(ComputerSymbols.choices, id: \.0) { choice in
                Label(choice.1, systemImage: choice.0).tag(choice.0)
            }
        } label: {
            Label(name, systemImage: symbol)
        }
        .pickerStyle(.menu)
        #if os(iOS)
        .accessibilityValue(ComputerSymbols.choices.first { $0.0 == symbol }?.1 ?? symbol)
        #endif
        .accessibilityIdentifier("chat-machine-icon-" + name)
    }
}
