#if os(macOS) && !CHATTERBOX_HEADLESS
import SwiftUI

struct StudioHostPicker: View {
    @Bindable var client: StudioClient
    private var filter: MacMachineFilter { .shared }

    private func select(_ value: String) {
        if client.active && !client.inChats { client.leave() }
        filter.selected = value
    }

    var body: some View {
        HStack(spacing: 7) {
            Menu {
                Button { select(MacMachineFilter.allMachines) } label: {
                    Label("All machines", systemImage: filter.isAll ? "checkmark" : "desktopcomputer.and.macbook")
                }
                Divider()
                ForEach(MacMachineFilter.computers, id: \.self) { computer in
                    let name = ComputerNames.shared.displayName(for: computer, fallback: computer)
                    Button { select(computer) } label: {
                        HStack {
                            if filter.selected == computer {
                                Image(systemName: "checkmark")
                            } else {
                                ComputerIcon(computer)
                            }
                            Text(name)
                        }
                    }
                }
            } label: {
                HStack(spacing: 7) {
                    if filter.isAll {
                        Image(systemName: "desktopcomputer.and.macbook")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    } else {
                        ComputerIcon(filter.selected)
                    }
                    Text(filter.displayLabel).fontWeight(.medium)
                }
            }
            .fixedSize()
            .accessibilityLabel("Machine filter: " + filter.displayLabel)
            .accessibilityIdentifier("studio-host-picker")
            .help("Filter threads by machine")
            if client.active {
                Button { client.showDetails.toggle() } label: {
                    Image(systemName: "sidebar.right")
                }.help("Host details").accessibilityLabel("Host details")
            }
        }
    }
}

struct StudioWorkspace: View {
    @Bindable var client: StudioClient
    @Environment(\.scenePhase) private var phase
    @State private var search = ""
    @State private var showList = true
    @State private var cards = true
    @AppStorage("studioWorkspaceShowsHubs") private var browsing = false
    @State private var selectedFolder = ""
    @State private var following = true
    @State private var focusRequest = 0
    var newChat: (() -> Void)? = nil
    var embedded = false
    let openLocal: () -> Void

    private var visible: [StudioThread] {
        client.threads.filter { search.isEmpty || $0.title.localizedCaseInsensitiveContains(search) || $0.backend.localizedCaseInsensitiveContains(search) }
    }
    private var working: [StudioThread] { client.threads.filter(\.running) }
    private var color: Color { client.connected ? .green : .orange }
    private func tint(_ thread: StudioThread) -> Color {
        switch thread.backend {
        case "codex": Color(red: 0.1, green: 0.72, blue: 0.61)
        case "gemini": .blue
        default: .orange
        }
    }

    var body: some View {
        GeometryReader { geo in
            let wide = geo.size.width >= (showList && !embedded ? 1040 : 790)
            HStack(spacing: 0) {
                if !embedded && showList {
                    sidebar.frame(width: geo.size.width < 820 ? 240 : 290)
                    Divider()
                }
                if !embedded && browsing, let catalog = client.catalog {
                    StudioFolderDetail(catalog: catalog, threads: client.threads, selection: $selectedFolder) { thread in
                        client.select(thread.id)
                        search = ""
                        browsing = false
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    conversation.frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                if wide && client.showDetails {
                    Divider()
                    StudioHostDetailsView(client: client, onSelectThread: { id in
                        browsing = false
                        client.select(id)
                    })
                    .frame(width: 302)
                }
            }
            .overlay(alignment: .trailing) {
                if client.showDetails && !wide {
                    StudioHostDetailsView(client: client, onSelectThread: { id in
                        browsing = false
                        client.select(id)
                    })
                    .frame(width: 302).shadow(radius: 12)
                }
            }
        }
        .frame(minWidth: embedded ? 0 : 675, minHeight: 510)
        .background(Color(nsColor: .textBackgroundColor))
        .task(id: client.selected) {
            following = true
            while !Task.isCancelled && client.active {
                await client.refresh()
                let seconds: Double = phase != .active ? 12 : !client.connected ? 7 : working.isEmpty ? 4 : 1.5
                do { try await Task.sleep(for: .seconds(seconds)) } catch { break }
            }
        }
        .onChange(of: client.revealCreated, initial: true) { _, id in
            guard id != nil else { return }
            browsing = false
            search = ""
            client.revealCreated = nil
            focusRequest += 1
        }
        .onChange(of: phase) { _, value in
            if value == .active { Task { await client.refresh(force: true) } }
        }
        .onExitCommand { client.leave() }
    }

    private var sidebar: some View {
        VStack(spacing: 12) {
            HStack {
                if let newChat {
                    Button(action: newChat) { Image(systemName: "square.and.pencil") }
                        .buttonStyle(.plain).help("New Chat").accessibilityLabel("New Chat")
                }
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search " + ComputerNames.shared.displayName(for: Flavor.otherComputer, fallback: Flavor.otherComputer), text: $search).textFieldStyle(.plain)
                if !search.isEmpty { Button { search = "" } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain) }
            }.padding(9).background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 10))
            if let catalog = client.catalog {
                Picker("Browse", selection: $browsing) {
                    Text("Threads").tag(false)
                    Text("Hubs").tag(true)
                }.pickerStyle(.segmented).labelsHidden()
                    .onChange(of: browsing, initial: true) { _, _ in
                        search = ""
                        if selectedFolder.isEmpty { selectedFolder = catalog.hubs.first?.root.folder ?? "library" }
                    }
            }
            if browsing, let catalog = client.catalog {
                StudioDirectory(catalog: catalog, search: $search, selection: $selectedFolder)
            } else {
                threadList
            }
            Button(action: openLocal) {
                HStack {
                    Image(systemName: "bubble.left.fill")
                    Text("Chatterbox").fontWeight(.semibold)
                    Spacer()
                    Text(ComputerNames.shared.displayName(for: Flavor.localComputer, fallback: Flavor.localComputer)).font(.caption).foregroundStyle(.secondary)
                    Image(systemName: "arrow.turn.up.left").font(.caption)
                }.padding(12).background(.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 12))
            }.buttonStyle(.plain).help("Return to Chatterbox on this Mac")
            HStack(spacing: 5) {
                Image(systemName: client.connected ? "lock.fill" : "network")
                Text(client.connected ? "Encrypted connection" : client.status)
                Spacer()
                Button { Task { await client.refresh(force: true) } } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.plain).keyboardShortcut("r").help("Refresh " + ComputerNames.shared.displayName(for: Flavor.otherComputer, fallback: Flavor.otherComputer))
            }.font(.caption).foregroundStyle(.secondary)
        }.padding(12).background(.bar)
    }

    private var threadList: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if search.isEmpty && !working.isEmpty {
                    Text("Activity").font(.headline).foregroundStyle(.secondary)
                    ForEach(working) { thread in row(thread, compact: true) }
                    Divider()
                }
                HStack {
                    Text("Threads").font(.headline).foregroundStyle(.secondary)
                    Spacer()
                    Picker("Layout", selection: $cards) {
                        Image(systemName: "list.bullet").tag(false)
                        Image(systemName: "square.grid.2x2").tag(true)
                    }.labelsHidden().pickerStyle(.segmented).frame(width: 78)
                }
                if visible.isEmpty && client.connected {
                    Text(search.isEmpty ? "No threads yet" : "No matching threads").foregroundStyle(.secondary)
                }
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: cards ? 2 : 1), spacing: 8) {
                    ForEach(visible) { thread in row(thread, compact: !cards) }
                }
            }.padding(.vertical, 3)
        }
    }

    private func icon(_ thread: StudioThread) -> some View {
        Image((Backend(rawValue: thread.backend) ?? .claude).iconName)
            .resizable().scaledToFit().frame(width: 16, height: 16).foregroundStyle(tint(thread))
    }

    private func row(_ thread: StudioThread, compact: Bool) -> some View {
        let chosen = thread.id == client.selected
        return Button { browsing = false; client.select(thread.id) } label: {
            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    icon(thread)
                    if compact { Text(thread.title).lineLimit(1) }
                    Spacer(minLength: 2)
                    if thread.waiting { Image(systemName: "exclamationmark.bubble").foregroundStyle(.orange) }
                    else if thread.running { ProgressView().controlSize(.mini) }
                    else if !compact { Text(thread.record.updatedAt, style: .time).font(.caption2).foregroundStyle(.secondary) }
                }
                if !compact { Text(thread.title).fontWeight(.medium).lineLimit(2, reservesSpace: true) }
            }
            .padding(compact ? 7 : 10).frame(maxWidth: .infinity, alignment: .leading)
            .background(chosen ? tint(thread).opacity(0.15) : Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 11))
            .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(chosen ? tint(thread) : Color.primary.opacity(0.09), lineWidth: chosen ? 1.5 : 1))
            .contentShape(Rectangle())
        }.buttonStyle(.plain).help(thread.title).accessibilityIdentifier("studio-thread-\(thread.id)")
    }

    private var conversation: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                if !embedded { Button { showList.toggle() } label: { Image(systemName: "sidebar.left") }.buttonStyle(.plain).help("Toggle threads") }
                if let thread = client.current { icon(thread) }
                let otherName = ComputerNames.shared.displayName(for: Flavor.otherComputer, fallback: Flavor.otherComputer)
                Text(client.selectedTitle ?? otherName).font(.headline).lineLimit(1)
                Spacer()
                Text(otherName).foregroundStyle(.secondary).font(.callout)
                Circle().fill(color).frame(width: 8, height: 8).accessibilityLabel(client.status)
            }.padding(.horizontal, 18).frame(height: 48)
            Divider()
            if let problem = client.problem {
                HStack {
                    Label(problem, systemImage: "wifi.exclamationmark")
                    Spacer()
                    Button("Retry") { Task { await client.refresh(force: true) } }
                }.padding(12).background(.orange.opacity(0.12)).font(.callout)
            }
            if let thread = client.current {
                if let detail = client.detail {
                    transcript(detail).id(thread.id)
                } else { Spacer(); if client.connected { ProgressView() }; Spacer() }
                composer(thread)
            } else if let selected = client.selected, let cached = client.directory.first(where: { $0.chat == selected }) {
                Spacer()
                if client.problem == nil { ProgressView() }
                else {
                    Label(cached.title, systemImage:"wifi.slash").font(.headline)
                    Text("Draft saved on " + ComputerNames.shared.displayName(for: Flavor.localComputer, fallback: Flavor.localComputer) + ". Sending is disabled until the host reconnects.")
                        .foregroundStyle(.secondary).font(.callout)
                }
                Spacer()
                composer(StudioThread(record: .init(id:cached.chat, title:cached.title, activeBackend:cached.backend,
                         updatedAt:cached.date,archivedAt:nil,assistantID:nil,items:[]),
                         running:false,revision:0,summary:nil,totalCount:nil,pendingItems:nil))
            } else if client.problem != nil {
                let otherName = ComputerNames.shared.displayName(for: Flavor.otherComputer, fallback: Flavor.otherComputer)
                ContentUnavailableView(otherName + " offline", systemImage: "wifi.slash", description: Text("Your drafts are saved on this Mac."))
            } else if !client.connected { Spacer(); ProgressView("Connecting to " + ComputerNames.shared.displayName(for: Flavor.otherComputer, fallback: Flavor.otherComputer) + "…"); Spacer() }
            else { ContentUnavailableView("No active threads", systemImage: "bubble.left.and.bubble.right", description: Text("Open a chat in \(Flavor.studioHost.appName) on \(ComputerNames.shared.displayName(for: Flavor.otherComputer, fallback: Flavor.otherComputer)) to see it here.")) }
        }
    }

    private func transcript(_ thread: StudioThread) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 17) {
                    if (thread.totalCount ?? 0) > thread.record.items.count {
                        if client.limit < 500 {
                            Button("Load earlier messages") { following = false; client.more() }.frame(maxWidth: .infinity)
                        } else { Text("Showing the last 500 items").font(.caption).foregroundStyle(.secondary) }
                    }
                    if thread.record.items.isEmpty { Text("Start a conversation on \(Flavor.otherComputer).").foregroundStyle(.secondary) }
                    ForEach(thread.record.items) { item in
                        if item.kind == "user" {
                            Text(verbatim: item.text).textSelection(.enabled).padding(13)
                                .background(tint(thread).opacity(0.19), in: RoundedRectangle(cornerRadius: 17))
                                .frame(maxWidth: .infinity, alignment: .trailing).padding(.leading, 45)
                        } else if item.kind == "assistant" {
                            VStack(alignment: .leading, spacing: 7) {
                                HStack { icon(thread); Text(thread.backend.capitalized).fontWeight(.semibold); Text("on " + Flavor.otherComputer).foregroundStyle(.secondary) }
                                Text(verbatim: item.text).textSelection(.enabled).lineSpacing(3).font(.body)
                            }
                        } else if item.kind == "notice", item.detail?.hasPrefix(ContextEdit.marker + ":") == true {
                            ContextEditCard(text: item.text)
                        } else if !item.text.isEmpty && item.kind != "thought" {
                            Text(verbatim: item.text).font(.callout).lineLimit(3).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                    }
                    if thread.running { HStack { ProgressView().controlSize(.small); Text(thread.summary?.action ?? "Working…").lineLimit(1) }.foregroundStyle(.secondary) }
                    Color.clear.frame(height: 2).id("studio-end")
                        .onAppear { following = true }.onDisappear { following = false }
                }.padding(22)
            }
            .defaultScrollAnchor(.bottom)
            .onChange(of: thread.revision) { if following { proxy.scrollTo("studio-end", anchor: .bottom) } }
            .overlay(alignment: .bottomTrailing) {
                if !following { Button { proxy.scrollTo("studio-end", anchor: .bottom) } label: {
                    Image(systemName: "arrow.down").padding(6)
                }.buttonStyle(.bordered).clipShape(Circle()).padding().help("Jump to bottom") }
            }
        }
    }

    private func composer(_ thread: StudioThread) -> some View {
        StudioComposerView(client: client, thread: thread, focusRequest: focusRequest) {
            following = true
        }
    }
}

/// Isolated composer subview so keystrokes and draft mutations do not re-render
/// StudioWorkspace's sidebar or 500-item transcript.
private struct StudioComposerView: View {
    @Bindable var client: StudioClient
    let thread: StudioThread
    let focusRequest: Int
    let onSend: () -> Void
    @FocusState private var typing: Bool

    private var tint: Color {
        switch thread.backend {
        case "codex": Color(red: 0.1, green: 0.72, blue: 0.61)
        case "gemini": .blue
        default: .orange
        }
    }

    private var icon: some View {
        Image((Backend(rawValue: thread.backend) ?? .claude).iconName)
            .resizable().scaledToFit().frame(width: 16, height: 16).foregroundStyle(tint)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            if client.sending == thread.id {
                Text("Sending to " + Flavor.otherComputer + "…").foregroundStyle(.secondary)
            } else if client.draft.pending != nil {
                Text(StudioLinkError.uncertain.localizedDescription).foregroundStyle(.orange)
                HStack {
                    Button("Keep as Draft") { client.resolve(keep: true) }
                    Button("Already Sent") { client.resolve(keep: false) }
                }
            } else if let message = client.message { Text(message).foregroundStyle(.orange) }
            if thread.waiting { Text("Answer the pending request on Duo or " + Flavor.otherComputer + ".").foregroundStyle(.secondary) }
            TextField(thread.running ? "Draft a follow-up…" : "Message " + Flavor.otherComputer + "…", text: Binding(get: { client.draft.text }, set: client.edit), axis: .vertical)
                .lineLimit(2...7).textFieldStyle(.plain).font(.body)
                .disabled(client.draft.pending != nil).focused($typing).accessibilityIdentifier("studio-composer")
                .onExitCommand { if typing { typing = false } }
            HStack {
                if client.draft.text.utf8.count > 16000 { Text("Message too long").foregroundStyle(.orange) }
                else if client.draft.text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("!") { Text("Shell commands are unavailable here.").foregroundStyle(.orange) }
                else if !client.connected || thread.running {
                    Text(client.draft.text.isEmpty ? "Draft only" : "Draft saved on this Mac").foregroundStyle(.secondary)
                }
                else { Text("⌘ Return to send").foregroundStyle(.secondary) }
                Spacer()
                icon
                Text(thread.backend.capitalized).foregroundStyle(tint)
                Button { Task { onSend(); await client.submit() } } label: {
                    Image(systemName: "arrow.up.circle.fill").font(.system(size: 29)).foregroundStyle(client.canSend ? tint : .secondary)
                }.keyboardShortcut(.return, modifiers: .command).disabled(!client.canSend).buttonStyle(.plain)
                    .accessibilityLabel("Send to " + Flavor.otherComputer).accessibilityIdentifier("studio-send")
            }.font(.callout)
        }.padding(14).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
            .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(tint.opacity(0.65)))
            .padding(14)
            .onChange(of: focusRequest) { _, _ in typing = true }
    }
}

/// Isolated details inspector so periodic `lastRefresh` and `pressure` updates only
/// redraw the details pane when open, never the main workspace or transcript.
private struct StudioHostDetailsView: View {
    @Bindable var client: StudioClient
    let onSelectThread: (UUID) -> Void

    private var working: [StudioThread] { client.threads.filter(\.running) }
    private var color: Color { client.connected ? .green : .orange }

    private func tint(_ thread: StudioThread) -> Color {
        switch thread.backend {
        case "codex": Color(red: 0.1, green: 0.72, blue: 0.61)
        case "gemini": .blue
        default: .orange
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Host details").font(.headline)
                Spacer()
                Button { client.showDetails = false } label: { Image(systemName: "xmark") }.buttonStyle(.plain).accessibilityLabel("Close host details")
            }.frame(height: 48)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    VStack(spacing: 9) {
                        Image(systemName: Flavor.onStudio ? "laptopcomputer" : "macstudio").font(.system(size: 58)).symbolRenderingMode(.hierarchical)
                        Text(Flavor.otherComputer).font(.title2.bold())
                        HStack { Circle().fill(color).frame(width: 8,height: 8); Text(client.status + (client.connected ? " · SSH" : "")) }
                            .foregroundStyle(.secondary)
                        if let date = client.lastRefresh { Text("Last update \(date, style: .time)").foregroundStyle(.secondary).font(.caption) }
                    }.padding(.vertical, 16).frame(maxWidth: .infinity)
                    Divider()
                    HStack { Text(client.connected ? "Working now" : "Last activity").bold(); Spacer(); Text(working.count == 1 ? "1 task" : "\(working.count) tasks").foregroundStyle(.secondary) }
                    if working.isEmpty { Text("No active tasks").foregroundStyle(.secondary) }
                    ForEach(working) { thread in
                        let chosen = thread.id == client.selected
                        Button { onSelectThread(thread.id) } label: {
                            HStack {
                                Image((Backend(rawValue: thread.backend) ?? .claude).iconName)
                                    .resizable().scaledToFit().frame(width: 16, height: 16).foregroundStyle(tint(thread))
                                Text(thread.title).lineLimit(1)
                                Spacer(minLength: 2)
                                if thread.waiting { Image(systemName: "exclamationmark.bubble").foregroundStyle(.orange) }
                                else if thread.running { ProgressView().controlSize(.mini) }
                            }
                            .padding(7).frame(maxWidth: .infinity, alignment: .leading)
                            .background(chosen ? tint(thread).opacity(0.15) : Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 11))
                            .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(chosen ? tint(thread) : Color.primary.opacity(0.09), lineWidth: chosen ? 1.5 : 1))
                            .contentShape(Rectangle())
                        }.buttonStyle(.plain).help(thread.title)
                    }
                    if let reading = client.pressure {
                        Divider()
                        Text("System usage").bold()
                        if let cpu = reading.cpuPercent { meter("CPU", cpu, .blue) }
                        if let memory = reading.memoryPercent { meter("Memory", memory, .purple) }
                        Text(reading.level.lowercased() == "ok" ? "Normal pressure" : "Pressure · " + reading.level.capitalized).foregroundStyle(.secondary).font(.callout)
                    }
                    Divider()
                    Label(Flavor.studioHost.appName, systemImage: "macstudio")
                    Text("Threads and agents run on " + Flavor.otherComputer + ". Unsent drafts stay on this Mac.").foregroundStyle(.secondary)
                }.padding(.vertical, 14)
            }
            Button { client.leave() } label: {
                Label("Return to " + Flavor.localComputer, systemImage: Flavor.onStudio ? "macstudio" : "laptopcomputer").frame(maxWidth: .infinity)
            }.controlSize(.large).padding(.vertical, 14)
        }.padding(.horizontal, 16).background(Color(nsColor: .controlBackgroundColor))
    }

    private func meter(_ name: String, _ value: Int, _ tint: Color) -> some View {
        VStack(spacing: 5) {
            HStack { Text(name); Spacer(); Text("\(value)%").monospacedDigit().foregroundStyle(.secondary) }
            GeometryReader { geometry in
                Capsule().fill(Color.primary.opacity(0.1))
                    .overlay(alignment: .leading) {
                        Capsule().fill(tint).frame(width: geometry.size.width * CGFloat(min(100, max(0,value))) / 100)
                    }
            }.frame(height: 6)
        }
    }
}
/// The browser selects workspace definitions, never a local session. Chat IDs
/// only come from the connected Studio, even if both Macs use the same Hub ID.
private struct StudioDirectory: View {
    let catalog: StudioCatalog
    @Binding var search: String
    @Binding var selection: String

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 4) {
                entry("Tools and Skills", "wrench.and.screwdriver", "library")
                if search.isEmpty {
                    heading("Hubs")
                    ForEach(catalog.hubs) { hub in
                        entry(hub.root.name, hub.playbook == nil ? "square.stack.3d.up" : "book", hub.root.folder,
                              count: hub.spaces.count)
                    }
                    heading("Playbooks")
                    ForEach(catalog.playbooks) { book in
                        entry(book.name, "books.vertical", book.folder)
                    }
                    heading("Chat folders")
                    ForEach(catalog.categories.sorted { $0.sortOrder < $1.sortOrder }) { category in
                        entry(category.name, "folder", category.id.uuidString)
                    }
                } else {
                    heading("Folders")
                    ForEach(catalog.folders.filter { $0.name.localizedCaseInsensitiveContains(search) }) { f in
                        entry(f.name, f.icon ?? "folder", f.folder)
                    }
                }
            }
        }
    }

    private func heading(_ name: String) -> some View {
        Text(name).font(.headline).foregroundStyle(.secondary).padding(.top, 11).padding(.leading, 6)
    }

    private func entry(_ name: String, _ icon: String, _ key: String, count: Int? = nil) -> some View {
        Button {
            selection = key
        } label: {
            HStack(spacing: 9) {
                Image(systemName: icon).frame(width: 17)
                Text(name).lineLimit(1)
                Spacer(minLength: 0)
                if let count { Text("\(count)").font(.caption.monospacedDigit()).foregroundStyle(.secondary) }
            }.padding(.horizontal, 9).frame(height: 31)
                .background(selection == key ? Color.accentColor.opacity(0.19) : .clear, in: RoundedRectangle(cornerRadius: 8))
                .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityIdentifier("studio-folder-" + key)
    }
}

private struct StudioFolderDetail: View {
    let catalog: StudioCatalog
    let threads: [StudioThread]
    @Binding var selection: String
    let show: (StudioThread) -> Void
    @State private var scope: String = "Overview"
    private var folder: StudioCatalog.Folder? { catalog.folders.first { $0.folder == selection } }
    private var category: StudioCatalog.Category? { catalog.categories.first { $0.id.uuidString == selection } }
    private var listing: [StudioThread] {
        if let folder { return catalog.threads(in: folder, all: threads) }
        if let category { return threads.filter { $0.record.chatCategoryID == category.id } }
        return []
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                if let parent = catalog.parent(of: selection) {
                    Button { selection = parent.folder } label: { Image(systemName:"chevron.left") }
                        .help("Back to " + parent.name).accessibilityLabel("Back to " + parent.name)
                }
                Text(folder?.name ?? category?.name ?? "Tools and Skills").font(.headline).lineLimit(1)
                Spacer()
                Text(Flavor.otherComputer).foregroundStyle(.secondary)
            }.padding(.horizontal, 18).frame(height: 48)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if let folder {
                        let path = folder.folder.components(separatedBy: "/\(Flavor.studioHost.appName)/").last ?? folder.folder
                        Label(path, systemImage: "folder").font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                        Picker("View", selection: $scope) {
                            ForEach(["Overview", "Context", "Tools and Skills"], id: \.self) { Text($0).tag($0) }
                        }.pickerStyle(.segmented).labelsHidden()
                        switch scope {
                        case "Context":
                            if let context = folder.context, !context.isEmpty {
                                Text(verbatim: context).lineSpacing(3).textSelection(.enabled)
                            } else {
                                Text("No separate context guide in this folder.").foregroundStyle(.secondary)
                            }
                        case "Tools and Skills":
                            capabilities(folder.tools ?? [], folder.unavailable ?? [], folder.skills ?? [])
                        default:
                            if let role = folder.role, !role.isEmpty { Text(verbatim: role).foregroundStyle(.secondary) }
                            if let books = folder.playbooks, !books.isEmpty {
                                Text("Playbooks · " + books.joined(separator: " · ")).font(.callout)
                            }
                            if !listing.isEmpty { threadRows }
                            let children = catalog.children(of: folder)
                            if !children.isEmpty {
                                Text("Spaces and folders").font(.headline)
                                LazyVGrid(columns: [GridItem(.adaptive(minimum: 170), spacing: 10)], spacing: 10) {
                                    ForEach(children) { child in
                                        Button { selection = child.folder } label: {
                                            HStack {
                                                Image(systemName: child.icon ?? "folder").foregroundStyle(Color.accentColor)
                                                Text(child.name).lineLimit(2).multilineTextAlignment(.leading)
                                                Spacer(minLength: 1)
                                                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                                            }.padding(.horizontal, 12).frame(height: 55)
                                                .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
                                                .contentShape(Rectangle())
                                        }.buttonStyle(.plain).accessibilityIdentifier("studio-space-" + child.folder)
                                    }
                                }
                            } else if listing.isEmpty {
                                Label("No threads on " + Flavor.otherComputer + " yet", systemImage: "bubble.left").foregroundStyle(.secondary)
                            }
                        }
                    } else if category != nil {
                        if listing.isEmpty {
                            Text("No Studio threads in this folder yet.").foregroundStyle(.secondary)
                        } else { threadRows }
                    } else {
                        capabilities(catalog.tools, catalog.unavailable, catalog.skills)
                    }
                }.padding(20).frame(maxWidth: .infinity, alignment: .leading)
            }.id(selection + scope)
        }.onChange(of: selection) { _,_ in scope = "Overview" }
    }

    private var threadRows: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Threads").font(.headline)
            ForEach(listing) { thread in
                Button { show(thread) } label: {
                    HStack {
                        Image(systemName: thread.record.assistantID != nil ? "person.crop.circle" : "bubble.left")
                        Text(thread.title).lineLimit(1)
                        Spacer()
                        Text(Backend.label(thread.backend)).foregroundStyle(.secondary)
                        Image(systemName: "chevron.right").font(.caption)
                    }.padding(10).background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 9))
                }.buttonStyle(.plain)
            }
        }
    }

    @ViewBuilder private func capabilities(_ tools: [String], _ unavailable: [String], _ skills: [String]) -> some View {
        capabilityList("Enabled tools", tools, "checkmark.circle", .green)
        if !unavailable.isEmpty {
            capabilityList("Needs setup on " + Flavor.otherComputer, unavailable, "wrench", .orange)
        }
        capabilityList("Skills", skills, "wand.and.stars", .accentColor)
    }

    private func capabilityList(_ title: String, _ names: [String], _ icon: String, _ tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack { Text(title).font(.headline); Text("\(names.count)").foregroundStyle(.secondary) }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 190), alignment: .leading)], alignment: .leading, spacing: 9) {
                ForEach(names, id: \.self) { name in
                    HStack { Image(systemName: icon).foregroundStyle(tint).frame(width: 16); Text(name).lineLimit(2) }
                }
            }
        }.padding(14).background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 12))
    }
}

#endif
