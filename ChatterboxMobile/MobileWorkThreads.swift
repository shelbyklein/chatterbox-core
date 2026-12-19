import SwiftUI

// Work threads on the phone (plans/work-threads.md): a project's front thread starts fresh
// Work threads: a session can spin off independent threads for real pieces of work,
// each with a brief, and their results come back here when they finish.
// report back. A front thread's About panel lists them with their state (a pill under its title
// counts the working ones); above a work thread's transcript, a header says whom it works for.

extension Companion.WorkThread {
    var stateLabel: String {
        switch state {
        case "working": "Working"
        case "needsYou": "Needs you"
        case "done": "Done"
        default: "Ready"
        }
    }
    var stateIcon: String {
        switch state {
        case "working": "circle.dotted"
        case "needsYou": "hand.raised.fill"
        case "done": "checkmark.circle.fill"
        default: "checkmark.circle"
        }
    }
    var stateColor: Color {
        switch state {
        case "working": .blue
        case "needsYou": .attention
        case "done": .secondary
        default: .green
        }
    }
}

/// Above a front thread's transcript: one-tap pills for its open work threads (Working, Needs you,
/// or Ready) so you can jump straight into any active work thread without opening About first.
struct MobileFrontWorkStrip: View {
    let summary: Companion.ChatSummary
    let detail: Companion.ChatDetail?
    let chats: [Companion.ChatSummary]
    let open: (Companion.ChatSummary) -> Void

    private var openThreads: [Companion.WorkThread] {
        guard summary.agentID == nil, summary.workOf == nil, !summary.isSidequest else { return [] }
        return (detail?.work ?? []).filter { $0.state != "done" }
    }

    var body: some View {
        if !openThreads.isEmpty {
            HStack(spacing: 8) {
                Image(systemName: "arrow.triangle.branch")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(openThreads) { thread in
                            Button {
                                open(chats.first { $0.id == thread.id } ?? .init(
                                    id: thread.id, title: thread.title, project: nil, subtitle: nil,
                                    backend: thread.backend, isRunning: thread.state == "working",
                                    isWaitingOnYou: thread.state == "needsYou", updatedAt: thread.updatedAt,
                                    workOf: summary.id
                                ))
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: thread.stateIcon)
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(thread.stateColor)
                                    Text(thread.title)
                                        .font(.caption.weight(.medium))
                                        .lineLimit(1)
                                }
                                .padding(.horizontal, 10).padding(.vertical, 5)
                                .background(Color.primary.opacity(0.07), in: Capsule())
                                .overlay(Capsule().strokeBorder(thread.stateColor.opacity(0.35), lineWidth: 1))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Open work thread \(thread.title), \(thread.stateLabel)")
                            .accessibilityIdentifier("work-strip-\(thread.id.uuidString)")
                        }
                    }
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(.bar)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("work-strip")
        }
    }
}

/// Above a work thread's transcript: the front thread it reports to, with a link back. (A front
/// thread's own work threads are in its About panel and its top work strip.)
struct MobileWorkHeader: View {
    let summary: Companion.ChatSummary
    let detail: Companion.ChatDetail?
    let chats: [Companion.ChatSummary]
    let open: (Companion.ChatSummary) -> Void
    @Environment(MobileStore.self) private var store
    @State private var starting = false

    var body: some View {
        if let front = summary.workOf, summary.sidechatOf != nil {
            let listed = chats.first { $0.id == front }
            let title = listed?.title ?? detail?.workOfTitle ?? "its front thread"
            HStack(spacing: 8) {
                Image(systemName: "arrow.triangle.branch")
                VStack(alignment: .leading, spacing: 2) {
                    Text("Work for \u{201C}\(title)\u{201D}. Its result goes back there.")
                        .font(.caption).lineLimit(2)
                    if let waiting = detail?.pressureWaiting {
                        Text(waiting).font(.caption.weight(.semibold)).foregroundStyle(.orange)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Button("Open") {
                    open(listed ?? .init(id: front, title: title, project: nil, subtitle: nil, backend: summary.backend,
                                         isRunning: false, isWaitingOnYou: false, updatedAt: Date()))
                }
                .font(.caption.weight(.semibold))
                .accessibilityLabel("Open \(title)")
                .accessibilityIdentifier("work-front-open")
                // Held while the Mac is under pressure (ChatSession+Pressure): start it anyway.
                if let waiting = detail?.pressureWaiting {
                    Button(starting ? "Starting\u{2026}" : "Start now") {
                        starting = true
                        Task { @MainActor in _ = try? await store.startHeldWork(summary.id); starting = false }
                    }
                    .font(.caption.weight(.semibold)).disabled(starting)
                    .accessibilityLabel("\(waiting). Start now")
                    .accessibilityIdentifier("work-start-now")
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 8)
            .background(.bar)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("work-header")
        }
    }
}

/// Start a Work Thread: its name, the brief it starts from, and its agent.
struct MobileWorkStartSheet: View {
    let summary: Companion.ChatSummary
    let start: (Companion.WorkStartRequest) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var brief = ""
    /// Empty: the front thread's own agent and model.
    @State private var agent = ""
    @State private var starting = false
    @State private var problem: String?
    private var ready: Bool {
        !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !brief.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !starting
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("What it's doing, in a few words", text: $title)
                        .accessibilityIdentifier("work-title")
                } header: { Text("Name") }
                Section {
                    TextField("What to do, what's decided, which files and plans to read, what to report", text: $brief, axis: .vertical)
                        .lineLimit(5...12)
                        .accessibilityIdentifier("work-brief")
                } header: { Text("Brief") } footer: {
                    Text("A fresh thread in this folder that starts from the brief alone, not this conversation. Its result comes back here when it finishes.")
                }
                Section("Model") {
                    Picker("Model", selection: $agent) {
                        Text("\(Backend.label(summary.backend)), as this session").tag("")
                        Text("Claude").tag("claude")
                        Text("Codex").tag("codex")
                        Text("Gemini").tag("gemini")
                    }
                    .pickerStyle(.inline).labelsHidden()
                }
                if let problem { Section { Text(problem).foregroundStyle(.orange) } }
            }
            .navigationTitle("Start a Work Thread")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Start", action: begin).fontWeight(.semibold).disabled(!ready)
                        .accessibilityIdentifier("work-start")
                }
            }
        }
        .presentationDetents([.large])
    }

    private func begin() {
        starting = true
        Task {
            defer { starting = false }
            do {
                try await start(.init(title: title.trimmingCharacters(in: .whitespacesAndNewlines), brief: brief.trimmingCharacters(in: .whitespacesAndNewlines),
                                      agent: agent.isEmpty || agent == summary.backend ? nil : agent))
                dismiss()
            } catch { problem = error.localizedDescription }
        }
    }
}
