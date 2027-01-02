import AVFoundation
import Observation
import SwiftUI

/// Hold-to-talk in the phone's message box: the microphone, with Apple's recognizer on the phone itself.
/// It only ever puts words in the box. It sends nothing, and answers and approves nothing.
@MainActor @Observable
final class MobileTalk {
    static let shared = MobileTalk()
    nonisolated static let enabledKey = "mobileVoiceEnabled"

    enum Phase { case idle, starting, listening, finishing }
    private(set) var phase = Phase.idle
    /// The chat being talked to.
    private(set) var holder: UUID?
    /// How loud, 0 to 1.
    private(set) var level: Double = 0
    /// When something new was last heard.
    private(set) var lastHeard = Date()

    @ObservationIgnored private var run = UUID()
    @ObservationIgnored private var microphone: Microphone?
    @ObservationIgnored private var listener: AnyObject?
    @ObservationIgnored private var deliver: (String, Bool) -> Void = { _, _ in }
    @ObservationIgnored private var starting: Task<Void, Error>?

    /// UI tests: what's "said" instead of listening. Simulators have no recognizer.
    private static let script = ProcessInfo.processInfo.environment["CHATTERBOX_TEST_TALK"]

    static var available: Bool {
        if script != nil { return true }
        if #available(iOS 26, *) { return SpeechListener.available }
        return false
    }

    /// `words` gets everything heard so far each time it changes, and once more (true) when it's final.
    /// `failed` is for when it can't listen; once the button is up, `end` throws that instead.
    func begin(_ chat: UUID, words: @escaping (String, Bool) -> Void, failed: @escaping (Error) -> Void) {
        guard phase == .idle else { return }
        MobileReader.shared.stop()
        let run = UUID()
        self.run = run
        holder = chat
        deliver = words
        level = 0
        lastHeard = Date()
        phase = .starting
        starting = Task {
            do { try await listen(run) } catch {
                if self.run == run, phase != .finishing { cancel(); failed(error) }
                throw error
            }
        }
    }

    private func listen(_ run: UUID) async throws {
        if let script = Self.script { return pretend(script, run) }
        guard #available(iOS 26, *) else { return }
        switch AVAudioApplication.shared.recordPermission {
        case .granted: break
        case .undetermined:
            _ = await AVAudioApplication.requestRecordPermission()
            throw MobileError(message: "Hold the microphone again to talk.")
        default:
            throw MobileError(message: "\(Flavor.current.appName) can't use the microphone. Turn it on in Settings → Apps → \(Flavor.current.appName).")
        }
        let listener = SpeechListener()
        self.listener = listener
        listener.onWords = { self.heard($0, run) }
        let microphone = Microphone()
        try await microphone.start(listener.take) { level in
            Task { @MainActor in if self.run == run { self.level = level } }
        }
        guard self.run == run else { microphone.stop(); return }
        self.microphone = microphone
        if phase == .starting {
            phase = .listening
            // You can feel when to start.
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        }
    }

    private func heard(_ words: String, _ run: UUID) {
        guard self.run == run, phase != .idle else { return }
        lastHeard = Date()
        deliver(words, false)
    }

    /// The button came up: what's been said is finished off, and handed over.
    func end() async throws {
        guard phase == .starting || phase == .listening else { return }
        let run = run
        let began = phase
        phase = .finishing
        defer { if self.run == run { reset() } }
        try await starting?.value
        // The thumb is often up before the last word is out.
        try? await Task.sleep(for: .milliseconds(150))
        guard self.run == run else { return }
        microphone?.stop()
        microphone = nil
        level = 0
        var words = ""
        if #available(iOS 26, *), let listener = listener as? SpeechListener { words = try await listener.finish() }
        else { words = pretended }
        guard self.run == run else { return }
        deliver(words, true)
        if words.isEmpty, began == .listening { throw MobileError(message: "I didn't catch any words. Hold the microphone while you talk.") }
    }

    /// Stops at once. What's in the box stays as it is: it's being sent, or you've left.
    func cancel() {
        guard phase != .idle else { return }
        starting?.cancel()
        microphone?.stop()
        if #available(iOS 26, *) { (listener as? SpeechListener)?.cancel() }
        reset()
    }

    private func reset() {
        run = UUID()
        phase = .idle; holder = nil; level = 0
        microphone = nil; listener = nil; starting = nil
        deliver = { _, _ in }
    }

    @ObservationIgnored private var pretended = ""
    private func pretend(_ script: String, _ run: UUID) {
        pretended = ""
        phase = phase == .starting ? .listening : phase
        Task {
            for word in script.split(separator: " ") {
                try? await Task.sleep(for: .milliseconds(150))
                guard self.run == run, phase == .listening else { return }
                pretended += (pretended.isEmpty ? "" : " ") + word
                level = 0.6
                heard(pretended, run)
            }
        }
    }

    /// The microphone, and the phone's sound set up for it.
    private final class Microphone: @unchecked Sendable {
        private let engine = AVAudioEngine()
        private var observer: NSObjectProtocol?

        func start(_ take: @escaping @Sendable (AVAudioPCMBuffer) -> Void, level: @escaping @Sendable (Double) -> Void) async throws {
            // Slow enough to be felt on the main thread.
            try await Task.detached(priority: .userInitiated) { [self] in
                let session = AVAudioSession.sharedInstance()
                try session.setCategory(.playAndRecord, mode: .default, options: [.allowBluetoothHFP, .defaultToSpeaker])
                try? session.setAllowHapticsAndSystemSoundsDuringRecording(true)
                try session.setActive(true)
                try listen(take, level)
            }.value
            // Headphones put in or taken out: the engine stops, and starts again with the new microphone.
            observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self] _ in
                Task.detached { try? self?.listen(take, level) }
            }
        }

        private func listen(_ take: @escaping @Sendable (AVAudioPCMBuffer) -> Void, _ level: @escaping @Sendable (Double) -> Void) throws {
            let input = engine.inputNode
            input.removeTap(onBus: 0)
            let format = input.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else { throw MobileError(message: "The microphone is being used by something else.") }
            input.installTap(onBus: 0, bufferSize: AVAudioFrameCount(format.sampleRate / 20), format: format) { buffer, _ in
                take(buffer)
                level(Self.loudness(buffer))
            }
            engine.prepare()
            try engine.start()
        }

        func stop() {
            if let observer { NotificationCenter.default.removeObserver(observer) }
            observer = nil
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            Task.detached { try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
        }

        private static func loudness(_ buffer: AVAudioPCMBuffer) -> Double {
            guard let samples = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return 0 }
            var sum: Float = 0
            for i in 0..<Int(buffer.frameLength) { sum += samples[i] * samples[i] }
            // Speech is around -45 to -15 dB.
            return min(1, max(0, (10 * log10(max(Double(sum) / Double(buffer.frameLength), 1e-9)) + 50) / 35))
        }
    }
}

/// The message box's microphone. Hold it while you talk, or tap it to talk and again when you've finished.
struct MobileTalkButton: View {
    let chat: UUID
    @Binding var draft: String
    @Binding var problem: String?

    @AppStorage(MobileTalk.enabledKey, store: AppPreferences.defaults) private var enabled = true
    @Environment(\.scenePhase) private var scenePhase
    private let talk = MobileTalk.shared
    @GestureState private var touching = false
    @State private var touched = Date()
    /// This touch is the one that ends it.
    @State private var ending = false

    private var mine: Bool { talk.holder == chat }
    private var phase: MobileTalk.Phase { mine ? talk.phase : .idle }

    var body: some View {
        if enabled, MobileTalk.available {
            Image(systemName: phase == .finishing ? "ellipsis" : mine ? "waveform" : "mic")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(mine ? Color.white : Color.secondary)
                .frame(width: 30, height: 30)
                .background {
                    if phase == .listening {
                        Circle().fill(Color.red.opacity(0.25)).scaleEffect(1 + talk.level * 0.35)
                            .animation(.easeOut(duration: 0.1), value: talk.level)
                    }
                    Circle().fill(phase == .listening ? Color.red : mine ? Color.secondary : Color.clear)
                }
                .frame(width: 44, height: 32)
                .contentShape(Rectangle().inset(by: -6))
                .offset(y: 2)
                .gesture(DragGesture(minimumDistance: 0).updating($touching) { _, on, _ in on = true })
                // Ends however the touch does, a call or a swipe from the edge included.
                .onChange(of: touching) { _, on in on ? down() : up() }
                .onChange(of: scenePhase) { _, now in if now == .background, mine { end() } }
                .onDisappear { if mine { end() } }
                .task(id: phase == .listening) {
                    // Tapped and forgotten: the microphone doesn't stay on.
                    while phase == .listening, !Task.isCancelled {
                        try? await Task.sleep(for: .seconds(1))
                        if phase == .listening, !touching, Date().timeIntervalSince(talk.lastHeard) > 20 { end() }
                    }
                }
                .accessibilityElement()
                .accessibilityLabel(mine ? "Stop Talking" : "Talk")
                .accessibilityValue(phase == .listening ? "Listening" : "")
                .accessibilityHint(mine ? "" : "Hold while you talk, or tap to start and again to stop. Your words go in the message box.")
                .accessibilityAddTraits(.isButton)
                .accessibilityIdentifier("hold-to-talk")
                .accessibilityAction { mine ? end() : begin() }
        }
    }

    private func down() {
        ending = mine
        touched = Date()
        mine ? end() : begin()
    }

    private func up() {
        // Shorter is a tap: it keeps listening until the next one.
        if !ending, mine, Date().timeIntervalSince(touched) > 0.4 { end() }
    }

    private func begin() {
        problem = nil
        let before = draft
        var last = before
        talk.begin(chat) { words, final in
            // Typed in the meantime: that stays, and the words go after it once they're final.
            if draft == last {
                draft = SpokenText.adding(words, to: before)
                last = draft
            } else if final {
                draft = SpokenText.adding(words, to: draft)
            }
        } failed: { problem = $0.localizedDescription }
    }

    private func end() {
        Task { do { try await talk.end() } catch { problem = error.localizedDescription } }
    }
}

/// "Read aloud" under a reply, and "Stop" while it's being read.
struct MobileReadAloudButton: View {
    let id: UUID
    let text: String
    let title: String

    @AppStorage(MobileTalk.enabledKey, store: AppPreferences.defaults) private var enabled = true
    @Environment(MobileStore.self) private var store
    private let reader = MobileReader.shared

    var body: some View {
        if enabled {
            let reading = reader.reading == id
            if reading, !reader.waiting {
                Button { reader.pause(!reader.paused) } label: {
                    Image(systemName: reader.paused ? "play.fill" : "pause.fill").frame(minWidth: 20, minHeight: 20).contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(reader.paused ? "Continue Reading" : "Pause Reading")
            }
            Button { reader.toggle(id, text: text, title: title) { [store] in try await store.speech($0) } } label: {
                Label(reading ? (reader.waiting ? "Getting ready…" : "Stop") : "Read aloud", systemImage: reading ? "stop.fill" : "speaker.wave.2")
            }
            .buttonStyle(.borderless)
            .accessibilityIdentifier("read-aloud")
            if reading, let why = reader.ownVoice {
                Text("iPhone voice").foregroundStyle(.tertiary).accessibilityLabel("Reading in the iPhone's voice. \(why)")
            }
            if let problem = reader.problem, problem.id == id { Text(problem.text).foregroundStyle(.orange) }
        }
    }
}
