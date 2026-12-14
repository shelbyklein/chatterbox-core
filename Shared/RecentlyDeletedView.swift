import SwiftUI

/// The Mac service owns the folder. Refresh on presentation and when returning from
/// another app so a change on the other device doesn't linger in the list.
struct RecentlyDeletedView: View {
    typealias Entry = Companion.DeletedThread
    let load: () async throws -> [Entry]
    let update: (UUID, Bool) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var entries: [Entry]?
    @State private var pending: Entry?
    @State private var busy = false
    @State private var error: String?
    @State private var notice: String?
    @State private var query = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Recently Deleted").font(.title2.bold())
                Spacer()
                Button { Task { await refresh() } } label: {
                    Label("Refresh", systemImage: "arrow.clockwise").labelStyle(.iconOnly)
                }
                .disabled(busy)
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            Text("Threads stay here for 30 days. Restore returns them to their original location.")
                .foregroundStyle(.secondary).font(.subheadline).fixedSize(horizontal: false, vertical: true)
            if let error {
                Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
            } else if let notice {
                Label(notice, systemImage: "checkmark.circle.fill").foregroundStyle(.secondary).font(.callout)
            }
            if let entries {
                if entries.count > 6 || !query.isEmpty {
                    TextField("Search deleted threads", text: $query).textFieldStyle(.roundedBorder)
                }
                let matches = entries.filter { query.isEmpty || $0.title.localizedCaseInsensitiveContains(query) }
                if matches.isEmpty {
                    ContentUnavailableView(query.isEmpty ? "No deleted threads" : "No matching threads",
                                           systemImage: query.isEmpty ? "trash" : "magnifyingglass")
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(matches) { entry in
                                Divider()
                                row(entry).padding(.vertical, 12)
                            }
                        }
                    }
                    .disabled(busy)
                }
            } else {
                ZStack { if busy { ProgressView() } }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        #if os(macOS)
        .frame(width: 550, height: 440)
        #endif
        .task { await refresh() }
        .onChange(of: phase) { if phase == .active { Task { await refresh() } } }
        .alert("Delete permanently?", isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
               presenting: pending) { entry in
            Button("Delete Permanently", role: .destructive) { Task { await change(entry, restore: false) } }
            Button("Cancel", role: .cancel) {}
        } message: { entry in
            Text("You won’t be able to restore “\(entry.title)” on any device.")
        }
    }

    private func row(_ entry: Entry) -> some View {
        let days = max(0, Int(ceil(entry.expiresAt.timeIntervalSinceNow / 86400)))
        let remaining = days == 0 ? "Expired" : days == 1 ? "Less than a day left" : "\(days) days left"
        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text(entry.title).font(.body.weight(.medium)).lineLimit(2)
                Text("\(entry.deletedAt.formatted(date: .abbreviated, time: .omitted)) · \(remaining)")
                    .font(.caption).foregroundStyle(.secondary)
                if entry.wasArchived {
                    Label("Archived", systemImage: "archivebox").font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
            Button("Restore") { Task { await change(entry, restore: true) } }
                .buttonStyle(.bordered).controlSize(.regular).disabled(days == 0)
                .accessibilityLabel("Restore \(entry.title)")
            Button(role: .destructive) { pending = entry } label: {
                Image(systemName: "trash").frame(minWidth: 36, minHeight: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain).foregroundStyle(.red)
            .accessibilityLabel("Permanently delete \(entry.title)")
        }
    }

    private func refresh() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        error = nil
        notice = nil
        do { entries = try await load() }
        catch { self.error = error.localizedDescription }
    }

    private func change(_ entry: Entry, restore: Bool) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        error = nil
        do {
            try await update(entry.id, restore)
            entries?.removeAll { $0.id == entry.id }
            if entries?.isEmpty == true { query = "" }
            notice = restore ? (entry.wasArchived ? "Restored to Archived" : "Thread restored") : "Thread permanently deleted"
        } catch { self.error = error.localizedDescription }
    }
}
