import AppKit
import SwiftUI

/// The composer's microphone with voice on: hold it to talk, or click for Apple Dictation as before.
struct HoldToTalkButton: View {
    let chat: UUID
    @Binding var draft: String
    @Binding var problem: String?
    let dictate: () -> Void
    let finished: () -> Void

    private let voice = VoiceMode.shared
    @State private var press: Task<Void, Never>?
    @State private var held = false

    private var mine: Bool { voice.holder == chat }
    private var phase: VoiceMode.Phase { mine ? voice.phase : .idle }

    var body: some View {
        Image(systemName: phase == .finishing ? "ellipsis" : mine ? "waveform" : "mic")
            .font(.system(size: 12.5, weight: mine ? .semibold : .medium))
            .foregroundStyle(mine ? Color.white : Color.secondary)
            .frame(width: 26, height: 26)
            .background {
                if mine {
                    Circle().fill(Color.red.opacity(0.25)).scaleEffect(1 + voice.level * 0.7)
                        .animation(.easeOut(duration: 0.1), value: voice.level)
                }
                Circle().fill(mine ? (phase == .finishing ? Color.secondary : Color.red) : Color.primary.opacity(0.07))
            }
            .contentShape(Circle())
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .local)
                .onChanged { _ in if press == nil { down() } }
                .onEnded { _ in up() })
            .onDisappear { if press != nil { held ? up() : cancel() } }
            .help("Hold to talk: your words go in the box for you to send. Click for Apple Dictation.")
            .accessibilityElement()
            .accessibilityLabel(mine ? "Listening" : "Talk")
            .accessibilityHint("Hold to talk, or click for Apple Dictation")
            .accessibilityAddTraits(.isButton)
            .accessibilityIdentifier("hold-to-talk")
            .accessibilityAction { dictate() }
    }

    private func cancel() { press?.cancel(); press = nil; held = false }

    private func down() {
        press = Task {
            // A click is over sooner than this.
            try? await Task.sleep(for: .milliseconds(160))
            guard !Task.isCancelled else { return }
            held = true
            talk()
            // The button can come up where nothing tells us (another window, a sheet).
            while held, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(300))
                if held, NSEvent.pressedMouseButtons & 1 == 0 { up() }
            }
        }
    }

    private func talk() {
        problem = nil
        let before = draft
        var last = before
        do {
            try voice.begin(chat) { words, final in
                // Typed in the meantime: that stays, and the words go after it once they're final.
                if draft == last {
                    draft = HeardWords.adding(words, to: before)
                    last = draft
                } else if final {
                    draft = HeardWords.adding(words, to: draft)
                }
            }
        } catch {
            problem = error.localizedDescription
        }
    }

    private func up() {
        let talked = held
        cancel()
        guard talked else { return dictate() }
        guard mine else { return }
        Task {
            do { try await voice.end() } catch { problem = error.localizedDescription }
            finished()
        }
    }
}

/// "Read aloud" under a reply, and "Stop" while it's being read.
struct ReadAloudButton: View {
    let id: UUID
    let text: String
    @AppStorage(VoiceMode.enabledKey) private var enabled = false
    private let voice = VoiceMode.shared

    var body: some View {
        if enabled {
            let reading = voice.reading == id
            Button { voice.read(id, text) } label: {
                Label(reading ? (voice.readingWaits ? "Getting ready…" : "Stop") : "Read aloud",
                      systemImage: reading ? "stop.fill" : "speaker.wave.2")
            }
            .buttonStyle(.plain)
            .foregroundStyle(reading ? AnyShapeStyle(.primary) : AnyShapeStyle(.tertiary))
            .help(reading ? "Stop reading. The agent's work carries on." : "Read this reply aloud")
            .accessibilityIdentifier("read-aloud")
            if let problem = voice.readingProblem, problem.id == id {
                Text(problem.text).foregroundStyle(.orange).lineLimit(1).help(problem.text)
            }
        }
    }
}

/// Settings → Voice: turning it on, and installing or removing what it needs.
struct VoiceSettingsView: View {
    @AppStorage(VoiceMode.enabledKey) private var enabled = false
    @State private var status: JSON?
    @State private var problem: String?
    @State private var removing = false

    private var installed: Bool { status?["installed"]?.bool == true }
    private var installing: String? { status?["installing"]?.string }

    var body: some View {
        Form {
            Section {
                Toggle("Talk to Chatterbox, and have replies read aloud", isOn: $enabled)
                    .disabled(!installed && !enabled)
                    .accessibilityIdentifier("voice-enabled")
                Text("Hold the microphone button in the message box and talk. Your words go in the box for you to read over and send. A quick click still starts Apple Dictation. Under each reply, Read aloud reads it to you.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                LabeledContent("Voice on this Mac") {
                    if status == nil { Text("Checking…").foregroundStyle(.secondary) }
                    else if let installing {
                        HStack(spacing: 8) { ProgressView().controlSize(.small); Text(installing).foregroundStyle(.secondary) }
                    } else if installed {
                        HStack(spacing: 10) {
                            Text(status?["running"]?.bool == true ? "Running" : "Installed").foregroundStyle(.secondary)
                            Button("Remove…") { removing = true }.accessibilityIdentifier("voice-remove")
                        }
                    } else {
                        Button("Install (4 GB)") { ask("install") }.accessibilityIdentifier("voice-install")
                    }
                }
                if let text = problem ?? status?["problem"]?.string {
                    Label(text, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
                }
                Text("What you say never leaves this Mac. The voice starts when you first use it, takes about 4 GB of memory, and stops after 10 minutes without use.")
                    .font(.caption).foregroundStyle(.secondary)
            } footer: {
                Text("Uses speech-to-speech by Hugging Face, Parakeet by NVIDIA (CC BY 4.0) and the Pocket voice by Kyutai (CC BY 4.0).")
                    .font(.caption2).foregroundStyle(.tertiary)
            }
        }
        .formStyle(.grouped)
        .task {
            while !Task.isCancelled {
                do { status = try await VoiceMode.shared.service(["action": "status"]) } catch { problem = error.localizedDescription }
                try? await Task.sleep(for: .seconds(installing == nil ? 5 : 1))
            }
        }
        .confirmationDialog("Remove voice from this Mac?", isPresented: $removing) {
            Button("Remove", role: .destructive) { enabled = false; ask("remove") }
        } message: {
            Text("This frees 4 GB. You can install it again any time.")
        }
    }

    private func ask(_ action: String) {
        problem = nil
        Task {
            do { status = try await VoiceMode.shared.service(["action": .string(action)]) } catch { problem = error.localizedDescription }
        }
    }
}
