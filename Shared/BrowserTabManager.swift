import SwiftUI

/// One list for both tab rails, independent of collapsed groups and session filters.
struct BrowserTabManager: View {
    enum Section: String, CaseIterable, Identifiable {
        case tabs = "Tabs", cleanup = "Clean Up", recent = "Closed"
        var id: Self { self }
    }
    typealias Row = BrowserLibrary.Row
    typealias Send = (BrowserLibrary.Request) async throws -> BrowserLibrary
    let send: Send
    let select: (Row) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var section: Section
    @State private var library = BrowserLibrary()
    @State private var query = ""
    @State private var selection: Set<String> = []
    @State private var busy = false
    @State private var problem: String?
    @State private var confirming = false
    @State private var settings = false
    @FocusState private var focused: Bool

    init(section: Section, send: @escaping Send, select: @escaping (Row) -> Void) {
        self.send = send
        self.select = select
        _section = State(initialValue: section)
    }

    private var filtered: [Row] {
        let rows = section == .recent ? library.recentlyClosed : library.rows
        return rows.filter { ($0.matches(query)) && (section != .cleanup || !$0.reasons.isEmpty) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 16) {
                Text(section == .recent ? "Recently Closed" : "Browser Tabs").font(.title3.bold())
                Spacer()
                Button { settings = true } label: { Image(systemName: "gearshape") }
                    .accessibilityLabel("Tab settings")
                Button("Done") { dismiss() }
            }
            Picker("View", selection: $section) {
                ForEach(Section.allCases) { item in Text(item.rawValue).tag(item) }
            }.pickerStyle(.segmented).labelsHidden()
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search tabs and groups", text: $query)
                    .textFieldStyle(.plain).focused($focused).accessibilityIdentifier("tab-search-field")
                    #if os(iOS)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    #endif
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("Clear search")
                }
            }
            .padding(10).background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
            if let problem {
                Text(problem).foregroundStyle(.red).font(.callout)
            } else if let note = library.message {
                Text(note).foregroundStyle(.secondary).font(.callout)
            } else if section == .cleanup {
                Text("Review tabs and empty groups. Pinned tabs, active work and pages with unsaved input are kept.")
                    .foregroundStyle(.secondary).font(.callout)
            } else if section == .recent {
                Text(library.options.recoveryDays == 0 ? "History is off." : "Reopen links for \(library.options.recoveryDays) days. Unsaved edits aren’t stored.")
                    .foregroundStyle(.secondary).font(.callout)
            }
            let matches = filtered
            if matches.isEmpty {
                if busy {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ContentUnavailableView(emptyTitle, systemImage: query.isEmpty ? "square.on.square" : "magnifyingglass")
                }
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(matches) { row in
                            rowView(row)
                            Divider()
                        }
                    }
                }
                .scrollDismissesKeyboard(.immediately)
                .disabled(busy)
            }
            HStack(spacing: 12) {
                Button { Task { await perform(.init(action: .list)) } } label: {
                    Image(systemName: "arrow.clockwise")
                }.accessibilityLabel("Refresh tabs")
                if busy { ProgressView().controlSize(.small) }
                if section == .cleanup {
                    let candidates = Set(matches.filter(\.isCandidate).map(\.id))
                    Button(selection == candidates && !selection.isEmpty ? "Deselect All" : "Select All") {
                        selection = selection == candidates ? [] : candidates
                    }.disabled(candidates.isEmpty)
                    Spacer()
                    Button("Close \(selection.count)", role: .destructive) { confirming = true }
                        .buttonStyle(.borderedProminent).disabled(selection.isEmpty)
                        .accessibilityIdentifier("cleanup-close")
                } else {
                    Text(matches.count == 1 ? "1 result" : "\(matches.count) results").foregroundStyle(.secondary)
                    Spacer()
                    if section == .tabs {
                        Button("Clean Up Tabs") { section = .cleanup }.buttonStyle(.bordered)
                    }
                }
            }.disabled(busy)
        }
        .padding(18)
        #if os(macOS)
        .frame(width: 540, height: 540)
        #endif
        .task {
            focused = section == .tabs
            await perform(.init(action: .list))
        }
        .onChange(of: section) {
            query = ""
            selection = []
            library.message = nil
            focused = section == .tabs
        }
        .onChange(of: query) { selection = [] }
        .sheet(isPresented: $settings, onDismiss: { Task { await perform(.init(action: .list)) } }) {
            VStack {
                HStack {
                    Text("Agent Browser").font(.headline)
                    Spacer()
                    Button("Done") { settings = false }
                }.padding()
                BrowserCleanupSettings(send: send)
            }
            #if os(macOS)
            .frame(width: 480, height: 420)
            #endif
        }
        .alert("Close selected tabs and remove selected groups?", isPresented: $confirming) {
            Button("Cancel", role: .cancel) {}
            Button("Close Selected", role: .destructive) {
                let targets = library.rows.filter { selection.contains($0.id) && $0.isCandidate }
                Task { await perform(.init(action: .cleanup, targets: targets)) }
            }
        } message: {
            Text("This affects all paired devices. Tabs that have changed or can’t be checked will stay open.")
        }
    }

    private var emptyTitle: String {
        if !query.isEmpty { return "No matches" }
        switch section {
        case .tabs: return "No open tabs"
        case .cleanup: return "Nothing to clean up"
        case .recent: return "No recently closed tabs"
        }
    }

    @ViewBuilder private func rowView(_ row: Row) -> some View {
        let selected = selection.contains(row.id)
        HStack(spacing: 10) {
            Button {
                switch section {
                case .tabs:
                    select(row)
                    dismiss()
                case .cleanup:
                    if selected { selection.remove(row.id) } else { selection.insert(row.id) }
                case .recent:
                    Task { await perform(.init(action: .recover, id: row.id)) }
                }
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: symbol(row, selected))
                        .foregroundStyle(selected || row.pinned ? Color.accentColor : .secondary)
                        .frame(width: 20)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(row.title).font(.body.weight(.medium)).lineLimit(1)
                        Text(subtitle(row)).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        if section == .cleanup {
                            Text(row.pinned ? "Pinned" : row.protectedBy ?? row.reasons.joined(separator: " · "))
                                .font(.caption.weight(.medium)).foregroundStyle(row.isCandidate ? Color.accentColor : .secondary)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 10).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled((section == .cleanup && !row.isCandidate) || (section == .tabs && row.saved?.isEmpty == true))
            .accessibilityIdentifier("tab-result-" + row.id)
            if section == .tabs && row.saved == nil {
                Button {
                    Task { await perform(.init(action: row.pinned ? .unpin : .pin, id: row.id)) }
                } label: {
                    Image(systemName: row.pinned ? "pin.fill" : "pin")
                        .foregroundStyle(row.pinned ? Color.accentColor : .secondary)
                        .frame(width: 40, height: 44).contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityLabel((row.pinned ? "Unpin " : "Pin ") + row.title)
            }
        }
    }

    private func subtitle(_ row: Row) -> String {
        if let saved = row.saved { return "\(saved.count) saved tabs" }
        let host = URL(string: row.url)?.host ?? row.url
        return [host, row.group].compactMap { $0 }.joined(separator: " · ")
    }

    private func symbol(_ row: Row, _ selected: Bool) -> String {
        if section == .recent { return "arrow.counterclockwise" }
        if section == .cleanup {
            if !row.isCandidate { return "lock" }
            return selected ? "checkmark.circle.fill" : "circle"
        }
        return row.saved == nil ? "globe" : "square.stack"
    }

    private func perform(_ request: BrowserLibrary.Request) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        problem = nil
        do {
            let result = try await send(request)
            if let opened = result.opened, let row = library.recentlyClosed.first(where: { $0.id == request.id }) {
                var tab = row
                tab.id = opened
                select(tab)
                dismiss()
            } else {
                selection = []
                library = result
            }
        } catch { problem = error.localizedDescription }
    }
}

struct BrowserCleanupSettings: View {
    let send: BrowserTabManager.Send
    @State private var options = BrowserLibrary.Options()
    @State private var loaded = false
    @State private var busy = false
    @State private var errorText: String?
    @State private var saved = false

    var body: some View {
        Form {
            Section {
                Toggle("Automatic cleanup", isOn: $options.automatic)
                Group {
                    Picker("Close inactive tabs", selection: $options.idleDays) { intervals([0, 1, 3, 7, 14, 30]) }
                    Toggle("Close tabs for archived threads", isOn: $options.closeArchived)
                    Picker("Remove unused saved groups", selection: $options.savedDays) { intervals([0, 7, 14, 30, 60, 90]) }
                }.disabled(!options.automatic)
            } footer: {
                Text("Applies to the shared Agent Browser on this Mac and paired devices. Cleanup runs in the background while the browser is headless.")
            }
            Section {
                Picker("Keep recently closed links", selection: $options.recoveryDays) { intervals([0, 1, 7, 14, 30]) }
            } footer: {
                Text("Shortening this period clears older links when you save. Turning it off clears all closed links.")
            }
            HStack {
                if let errorText { Text(errorText).foregroundStyle(.red) }
                else if saved { Label("Saved", systemImage: "checkmark") }
                Spacer()
                Button(loaded ? "Save" : "Reload") { Task { await change(save: loaded) } }
                    .buttonStyle(.borderedProminent)
            }
        }
        .formStyle(.grouped)
        .disabled(busy)
        .onChange(of: options) { saved = false }
        .task { await change(save: false) }
    }

    private func intervals(_ days: [Int]) -> some View {
        ForEach(days, id: \.self) { day in
            Text(day == 0 ? "Off" : day == 1 ? "1 day" : "\(day) days").tag(day)
        }
    }

    private func change(save: Bool) async {
        busy = true
        defer { busy = false }
        do {
            let result = try await send(.init(action: save ? .configure : .list, options: save ? options : nil))
            options = result.options
            loaded = true
            saved = save
            errorText = nil
        } catch { errorText = error.localizedDescription }
    }
}
