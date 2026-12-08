import SwiftUI

/// Each scope on the Desk (a Studio or project a card belongs to) in its own color, on the Mac
/// and the phone (Shelby, 2026-12-08: "show the scope tag above the title always. give each tag
/// a unique color"). A scope keeps its color by name; when two would land on the same one, the
/// later name (alphabetically) takes the next free color, so no two scopes on the Desk match.
enum DeskScopeColor {
    static let palette: [Color] = [.blue, .orange, .green, .purple, .pink, .teal, .indigo, .red, .mint, .brown, .cyan, .yellow]

    /// A slot for every name, distinct while there are no more names than colors. Keyed by the
    /// lowercased name (a card's place and its filter can differ in case).
    static func assign(_ names: some Sequence<String>) -> [String: Color] {
        var taken = Set<Int>(), result: [String: Color] = [:]
        for name in Set(names.map { $0.lowercased() }).sorted() {
            var slot = home(name)
            if taken.count < palette.count { while taken.contains(slot) { slot = (slot + 1) % palette.count } }
            taken.insert(slot)
            result[name] = palette[slot]
        }
        return result
    }

    /// A name's own slot (FNV-1a over its lowercased letters), stable from run to run.
    static func color(_ name: String, in colors: [String: Color]) -> Color { colors[name.lowercased()] ?? palette[home(name)] }

    static func home(_ name: String) -> Int {
        var hash: UInt64 = 14695981039346656037
        for byte in name.lowercased().utf8 { hash ^= UInt64(byte); hash &*= 1099511628211 }
        return Int(hash % UInt64(palette.count))
    }
}

private struct DeskScopeColorsKey: EnvironmentKey { static let defaultValue: [String: Color] = [:] }
extension EnvironmentValues {
    /// The Desk's scopes and their colors (DeskScopeColor.assign), set by the board.
    var deskScopeColors: [String: Color] {
        get { self[DeskScopeColorsKey.self] }
        set { self[DeskScopeColorsKey.self] = newValue }
    }
}

/// A card's scope, above its title, in the scope's color.
struct DeskScopeTag: View {
    let name: String
    var icon: String? = nil
    @Environment(\.deskScopeColors) private var colors
    var body: some View {
        let color = DeskScopeColor.color(name, in: colors)
        HStack(spacing: 4) {
            if let icon { Image(systemName: icon).imageScale(.small) }
            Text(name).lineLimit(1)
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(color)
        .padding(.horizontal, 7).padding(.vertical, 2)
        .background(Capsule().fill(color.opacity(0.18)))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("In \(name)")
        .accessibilityIdentifier("desk-scope-tag")
    }
}
