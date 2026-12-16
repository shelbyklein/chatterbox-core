#if CHATTERBOX_DEV && !CHATTERBOX_HEADLESS
import SwiftUI

struct StudioHostPicker: View {
    @Bindable var client: StudioClient
    var body: some View {
        HStack(spacing: 7) {
            Menu {
                Button { client.leave() } label: { Label("This Mac", systemImage: client.active ? "laptopcomputer" : "checkmark") }
                Button { client.enter() } label: { Label("Mac Studio", systemImage: client.active ? "checkmark" : "macstudio") }
            } label: {
                HStack(spacing: 7) {
                    if client.active {
                        Circle().fill(client.connected ? Color.green : .orange).frame(width: 8, height: 8)
                    } else {
                        Image(systemName: "laptopcomputer")
                    }
                    Text(client.active ? "Mac Studio" : "This Mac").fontWeight(.medium)
                }
            }
            .fixedSize()
            .accessibilityLabel(client.active ? "Mac Studio, \(client.status)" : "This Mac")
            .accessibilityIdentifier("studio-host-picker")
            .help("Switch between this Mac and Mac Studio")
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
    @State private var following = true
    @FocusState private var typing: Bool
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
            let wide = geo.size.width >= (showList ? 1040 : 790)
            HStack(spacing: 0) {
                if showList {
                    sidebar.frame(width: geo.size.width < 820 ? 216 : 270)
                    Divider()
                }
                conversation.frame(maxWidth: .infinity, maxHeight: .infinity)
                if wide && client.showDetails {
                    Divider()
                    hostDetails.frame(width: 302)
                }
            }
            .overlay(alignment: .trailing) {
                if client.showDetails && !wide {
                    hostDetails.frame(width: 302).shadow(radius: 12)
                }
            }
        }
        .frame(minWidth: 675, minHeight: 510)
        .background(Color(nsColor: .textBackgroundColor))
        .task(id: client.selected) {
            following = true
            while !Task.isCancelled && client.active {
                await client.refresh()
                let seconds: Double = phase != .active ? 12 : !client.connected ? 7 : working.isEmpty ? 4 : 1.5
                do { try await Task.sleep(for: .seconds(seconds)) } catch { break }
            }
        }
        .onChange(of: phase) { _, value in
            if value == .active { Task { await client.refresh(force: true) } }
        }
        .onExitCommand { if typing { typing = false } else { client.leave() } }
    }

    private var sidebar: some View {
        VStack(spacing: 12) {
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search Studio", text: $search).textFieldStyle(.plain)
                if !search.isEmpty { Button { search = "" } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain) }
            }.padding(9).background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 10))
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
                        Text(search.isEmpty ? "No Studio threads yet" : "No matching threads").foregroundStyle(.secondary)
                    }
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: cards ? 2 : 1), spacing: 8) {
                        ForEach(visible) { thread in row(thread, compact: !cards) }
                    }
                }.padding(.vertical, 3)
            }
            Button(action: openLocal) {
                HStack {
                    Image(systemName: "bubble.left.fill")
                    Text("Chatterbox").fontWeight(.semibold)
                    Spacer()
                    Text("This Mac").font(.caption).foregroundStyle(.secondary)
                    Image(systemName: "arrow.turn.up.left").font(.caption)
                }.padding(12).background(.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 12))
            }.buttonStyle(.plain).help("Return to Chatterbox on this Mac")
            HStack(spacing: 5) {
                Image(systemName: client.connected ? "lock.fill" : "network")
                Text(client.connected ? "Encrypted connection" : client.status)
                Spacer()
                Button { Task { await client.refresh(force: true) } } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.plain).keyboardShortcut("r").help("Refresh Studio")
            }.font(.caption).foregroundStyle(.secondary)
        }.padding(12).background(.bar)
    }

    private func icon(_ thread: StudioThread) -> some View {
        Image((Backend(rawValue: thread.backend) ?? .claude).iconName)
            .resizable().scaledToFit().frame(width: 16, height: 16).foregroundStyle(tint(thread))
    }

    private func row(_ thread: StudioThread, compact: Bool) -> some View {
        let chosen = thread.id == client.selected
        return Button { client.select(thread.id) } label: {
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
                Button { showList.toggle() } label: { Image(systemName: "sidebar.left") }.buttonStyle(.plain).help("Toggle threads")
                if let thread = client.current { icon(thread) }
                Text(client.current?.title ?? "Mac Studio").font(.headline).lineLimit(1)
                Spacer()
                Text("Mac Studio").foregroundStyle(.secondary).font(.callout)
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
            } else if client.problem != nil {
                ContentUnavailableView("Studio offline", systemImage: "macstudio", description: Text("Your Studio drafts are saved on this Mac."))
            } else if !client.connected { Spacer(); ProgressView("Connecting to Mac Studio…"); Spacer() }
            else { ContentUnavailableView("No active threads", systemImage: "bubble.left.and.bubble.right", description: Text("Open a chat on Mac Studio or Duo Dev to see it here.")) }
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
                    if thread.record.items.isEmpty { Text("Start a conversation on Mac Studio.").foregroundStyle(.secondary) }
                    ForEach(thread.record.items) { item in
                        if item.kind == "user" {
                            Text(verbatim: item.text).textSelection(.enabled).padding(13)
                                .background(tint(thread).opacity(0.19), in: RoundedRectangle(cornerRadius: 17))
                                .frame(maxWidth: .infinity, alignment: .trailing).padding(.leading, 45)
                        } else if item.kind == "assistant" {
                            VStack(alignment: .leading, spacing: 7) {
                                HStack { icon(thread); Text(thread.backend.capitalized).fontWeight(.semibold); Text("on Mac Studio").foregroundStyle(.secondary) }
                                Text(verbatim: item.text).textSelection(.enabled).lineSpacing(3).font(.body)
                            }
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
        VStack(alignment: .leading, spacing: 9) {
            if client.sending == thread.id {
                Text("Sending to Mac Studio…").foregroundStyle(.secondary)
            } else if client.draft.pending != nil {
                Text(StudioLinkError.uncertain.localizedDescription).foregroundStyle(.orange)
                HStack {
                    Button("Keep as Draft") { client.resolve(keep: true) }
                    Button("Already Sent") { client.resolve(keep: false) }
                }
            } else if let message = client.message { Text(message).foregroundStyle(.orange) }
            if thread.waiting { Text("Answer the pending request on Duo or Mac Studio.").foregroundStyle(.secondary) }
            TextField(thread.running ? "Draft a follow-up…" : "Message Mac Studio…", text: Binding(get: { client.draft.text }, set: client.edit), axis: .vertical)
                .lineLimit(2...7).textFieldStyle(.plain).font(.body)
                .disabled(client.draft.pending != nil).focused($typing).accessibilityIdentifier("studio-composer")
            HStack {
                if client.draft.text.utf8.count > 16000 { Text("Message too long").foregroundStyle(.orange) }
                else if client.draft.text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("!") { Text("Shell commands are unavailable here.").foregroundStyle(.orange) }
                else if !client.connected || thread.running {
                    Text(client.draft.text.isEmpty ? "Draft only" : "Draft saved on this Mac").foregroundStyle(.secondary)
                }
                else { Text("⌘ Return to send").foregroundStyle(.secondary) }
                Spacer()
                icon(thread)
                Text(thread.backend.capitalized).foregroundStyle(tint(thread))
                Button { Task { following = true; await client.submit() } } label: {
                    Image(systemName: "arrow.up.circle.fill").font(.system(size: 29)).foregroundStyle(client.canSend ? tint(thread) : .secondary)
                }.keyboardShortcut(.return, modifiers: .command).disabled(!client.canSend).buttonStyle(.plain)
                    .accessibilityLabel("Send to Mac Studio").accessibilityIdentifier("studio-send")
            }.font(.callout)
        }.padding(14).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
            .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(tint(thread).opacity(0.65)))
            .padding(14)
    }

    private var hostDetails: some View {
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
                        Image(systemName: "macstudio").font(.system(size: 58)).symbolRenderingMode(.hierarchical)
                        Text("Mac Studio").font(.title2.bold())
                        HStack { Circle().fill(color).frame(width: 8,height: 8); Text(client.status + (client.connected ? " · SSH" : "")) }
                            .foregroundStyle(.secondary)
                        if let date = client.lastRefresh { Text("Last update \(date, style: .time)").foregroundStyle(.secondary).font(.caption) }
                    }.padding(.vertical, 16).frame(maxWidth: .infinity)
                    Divider()
                    HStack { Text(client.connected ? "Working now" : "Last activity").bold(); Spacer(); Text(working.count == 1 ? "1 task" : "\(working.count) tasks").foregroundStyle(.secondary) }
                    if working.isEmpty { Text("No active tasks").foregroundStyle(.secondary) }
                    ForEach(working) { thread in row(thread, compact: true) }
                    if let reading = client.pressure {
                        Divider()
                        Text("System usage").bold()
                        if let cpu = reading.cpuPercent { meter("CPU", cpu, .blue) }
                        if let memory = reading.memoryPercent { meter("Memory", memory, .purple) }
                        Text(reading.level.lowercased() == "ok" ? "Normal pressure" : "Pressure · " + reading.level.capitalized).foregroundStyle(.secondary).font(.callout)
                    }
                    Divider()
                    Label("Chatterbox Dev", systemImage: "macstudio")
                    Text("Threads and agents run on the Studio. Unsent drafts stay on this Mac.").foregroundStyle(.secondary)
                }.padding(.vertical, 14)
            }
            Button { client.leave() } label: {
                Label("Return to This Mac", systemImage: "laptopcomputer").frame(maxWidth: .infinity)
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
#endif
