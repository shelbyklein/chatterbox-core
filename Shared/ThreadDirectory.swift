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

struct ComputerLabel: View {
    let name: String
    var offline = false

    var body: some View {
        Label(name, systemImage: name.localizedCaseInsensitiveContains("Studio") ? "macstudio" : "laptopcomputer")
            .labelStyle(.titleAndIcon)
            .font(.caption.weight(.medium))
            .lineLimit(1).truncationMode(.middle)
            .foregroundStyle(offline ? Color.secondary : Color.primary.opacity(0.78))
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(Color.primary.opacity(0.07), in: Capsule())
    }
}

struct DirectoryRow: View {
    let row: ThreadListing
    let selected: Bool
    let offline: Bool
    let open: () -> Void
    var body: some View {
        Button(action: open) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text(verbatim: row.title.isEmpty ? "New chat" : row.title)
                        .font(.body.weight(.medium)).lineLimit(2).multilineTextAlignment(.leading)
                    Spacer(minLength: 2)
                    if offline {
                        Image(systemName:"wifi.slash").foregroundStyle(.secondary)
                    } else if row.waiting {
                        Image(systemName:"exclamationmark.circle.fill").foregroundStyle(.orange)
                    } else if row.running {
                        Image(systemName:"ellipsis.circle.fill").foregroundStyle(Color.accentColor)
                    }
                }
                HStack(spacing: 6) {
                    ComputerLabel(name: row.label, offline: offline)
                    Text(row.backend.capitalized).lineLimit(1)
                    Spacer(minLength: 0)
                    Text(row.date, style: .relative).lineLimit(1)
                }.font(.caption).foregroundStyle(.secondary)
            }
            .padding(.vertical, 9).padding(.horizontal, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(selected ? Color.accentColor.opacity(0.17) : Color.primary.opacity(0.045),
                        in: RoundedRectangle(cornerRadius: 11))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(row.title + ", " + row.label)
        .accessibilityValue(offline ? "Offline" : row.waiting ? "Needs you" : row.running ? "Working" : "Idle")
        .accessibilityIdentifier("computer-thread-" + row.computer + "-" + row.chat.uuidString)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
