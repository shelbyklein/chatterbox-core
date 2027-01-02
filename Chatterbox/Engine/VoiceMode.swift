import AVFoundation
import Foundation
import Observation

/// Hold-to-talk and reading replies aloud, on this Mac. The helper that listens and speaks is the
/// service's to run (ChatterboxDaemon/VoiceHelper.swift); this is the window's end: the microphone, the
/// speakers and one connection between them, kept open while the helper runs.
///
/// It only ever turns speech into words for the message box, and a reply's words into speech. It sends
/// no message, answers no question and gives no approval.
@MainActor @Observable
final class VoiceMode {
    static let shared = VoiceMode()
    nonisolated static let enabledKey = "voiceModeEnabled"

    enum Phase: Equatable { case idle, starting, listening, finishing }
    private(set) var phase = Phase.idle
    /// Whose microphone button is held.
    private(set) var holder: UUID?
    /// How loud, 0 to 1.
    private(set) var level: Double = 0
    /// The reply being read.
    private(set) var reading: UUID?
    /// Its first sound hasn't played yet.
    private(set) var readingWaits = false
    /// The reply that couldn't be read, and why.
    private(set) var readingProblem: (id: UUID, text: String)?

    @ObservationIgnored var service: (JSON) async throws -> JSON = { try await RuntimeClient.shared.request("voice", body: $0, timeout: .seconds(50)) }
    @ObservationIgnored var microphone: any VoiceMicrophone = Microphone()
    @ObservationIgnored var speaker: any VoiceSpeaker = Speaker()
    @ObservationIgnored private var line: VoiceLine?
    @ObservationIgnored private var connecting: Task<Void, Error>?
    @ObservationIgnored private var heard = HeardWords()
    /// Said before the helper was ready.
    @ObservationIgnored private var early: [Data] = []
    @ObservationIgnored private var hearing = false
    @ObservationIgnored private var heldSince = Date()
    @ObservationIgnored private var deliver: (String, Bool) -> Void = { _, _ in }
    @ObservationIgnored private var readTask: Task<Void, Never>?
    /// The helper's reading of one piece: asked for, and its id once it answers.
    @ObservationIgnored private var responding = false
    @ObservationIgnored private var response: String?
    @ObservationIgnored private var wantsSound = false
    @ObservationIgnored private var lastTouch = Date.distantPast

    nonisolated static let rate = 24_000.0

    struct Problem: LocalizedError {
        let errorDescription: String?
        init(_ text: String) { errorDescription = text }
    }

    // MARK: Talking

    /// The button went down. `words` gets everything heard so far each time it changes, and once more
    /// (true) when it's final.
    func begin(_ holder: UUID, words: @escaping (String, Bool) -> Void) throws {
        guard phase == .idle else { return }
        stopReading()
        try microphone.allowed()
        heard = HeardWords(); early = []; hearing = false
        try microphone.start { [weak self] sound, level in self?.took(sound, level: level) }
        self.holder = holder
        deliver = words
        heldSince = Date()
        level = 0
        phase = line == nil ? .starting : .listening
        Task {
            do {
                try await connect()
                guard self.holder == holder, phase == .starting || phase == .listening || phase == .finishing else { return }
                touch()
                early.forEach(send)
                early = []
                hearing = true
                if phase == .starting { phase = .listening }
            } catch {
                guard self.holder == holder else { return }
                failure = error
            }
        }
    }

    @ObservationIgnored private var failure: Error?

    private func took(_ sound: Data, level: Double) {
        guard phase == .starting || phase == .listening else { return }
        self.level = level
        if hearing { send(sound) } else { early.append(sound) }
        if Date().timeIntervalSince(lastTouch) > 60 { touch() }
    }

    private func send(_ sound: Data) {
        line?.send(["type": "input_audio_buffer.append", "audio": .string(sound.base64EncodedString())])
    }

    /// The button came up: what's been said is finished off, and handed over.
    func end() async throws {
        guard phase == .starting || phase == .listening else { return }
        microphone.stop()
        level = 0
        phase = .finishing
        defer {
            phase = .idle; holder = nil; early = []; hearing = false; failure = nil
            deliver = { _, _ in }
        }
        // Still waking up: everything said so far is kept, and goes the moment it's ready.
        while !hearing {
            if let failure { throw failure }
            try await Task.sleep(for: .milliseconds(30))
        }
        // A second of quiet tells it you've finished, without waiting for one.
        send(Data(count: Int(Self.rate) * 2))
        let asked = Date()
        while Date().timeIntervalSince(asked) < 10 {
            try await Task.sleep(for: .milliseconds(30))
            guard line != nil else { throw Problem("Voice stopped before it finished listening. Hold the button to try again.") }
            if heard.unsettled { continue }
            if Date().timeIntervalSince(asked) > (heard.started ? 0.25 : 0.9) { break }
        }
        let text = heard.text
        deliver(text, true)
        if text.isEmpty, Date().timeIntervalSince(heldSince) > 1 {
            throw Problem("I didn't catch any words. Check the microphone in System Settings → Sound, then hold the button and try again.")
        }
    }

    // MARK: Reading

    func read(_ id: UUID, _ markdown: String) {
        let again = reading == id
        stopReading()
        guard !again, phase == .idle else { return }
        let pieces = SpokenText.pieces(markdown)
        guard !pieces.isEmpty else { readingProblem = (id, "Nothing here to read"); return }
        reading = id
        readingWaits = true
        readTask = Task {
            do {
                try await connect()
                // Stopped before it began: the speaker may be someone else's by now.
                try Task.checkCancellation()
                try speaker.start()
                for piece in pieces {
                    while responding { try await Task.sleep(for: .milliseconds(20)) }
                    try Task.checkCancellation()
                    touch()
                    responding = true; response = nil; wantsSound = true
                    line?.send(["type": "response.create", "response": [
                        "conversation": "none", "output_modalities": ["audio"],
                        "input": [["type": "message", "role": "user", "content": [["type": "input_text", "text": .string(piece)]]]]]])
                    while responding {
                        try await Task.sleep(for: .milliseconds(20))
                        guard line != nil else { throw Problem("Voice stopped") }
                    }
                }
                while speaker.playing {
                    try await Task.sleep(for: .milliseconds(50))
                    if Date().timeIntervalSince(lastTouch) > 60 { touch() }
                }
                finishReading()
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled else { return }
                finishReading()
                readingProblem = (id, error.localizedDescription)
            }
        }
    }

    func stopReading() {
        readingProblem = nil
        guard reading != nil else { return }
        readTask?.cancel()
        if responding { line?.send(["type": "response.cancel"]) }
        finishReading()
    }

    private func finishReading() {
        speaker.stop()
        wantsSound = false
        reading = nil; readingWaits = false; readTask = nil
    }

    // MARK: The connection

    private func touch() {
        lastTouch = Date()
        Task { _ = try? await service(["action": "touch"]) }
    }

    private func connect() async throws {
        if line != nil { return }
        if let connecting { return try await connecting.value }
        let task = Task {
            // It takes one connection, and is slow to let go of the last.
            for attempt in 0..<12 {
                let reply = try await service(["action": "start"])
                guard let port = reply["port"]?.int, let key = reply["key"]?.string else { throw Problem("Voice couldn't start.") }
                let line = VoiceLine(port: port, key: key)
                if await line.open() {
                    line.onEvent = { [weak self] event in self?.take(event) }
                    line.onClose = { [weak self, weak line] in if self?.line === line { self?.closed() } }
                    let pcm: JSON = ["type": "audio/pcm", "rate": .number(Self.rate)]
                    // It never answers by itself: that's the agent's job, once you've sent the message.
                    line.send(["type": "session.update", "session": ["type": "realtime", "audio": [
                        "input": ["format": pcm, "turn_detection": ["type": "server_vad", "create_response": false, "interrupt_response": false, "silence_duration_ms": 700]],
                        "output": ["format": pcm]]]])
                    self.line = line
                    responding = false
                    return
                }
                try await Task.sleep(for: .milliseconds(attempt < 4 ? 150 : 500))
            }
            throw Problem("Voice is busy. Try again in a moment.")
        }
        connecting = task
        defer { connecting = nil }
        try await task.value
    }

    private func closed() {
        line = nil
        responding = false; response = nil
    }

    private func take(_ event: JSON) {
        switch event["type"]?.string {
        case "response.created":
            response = event["response"]?["id"]?.string
        case "response.output_audio.delta":
            guard wantsSound, reading != nil, response != nil, event["response_id"]?.string == response,
                  let sound = event["delta"]?.string.flatMap({ Data(base64Encoded: $0) }) else { return }
            readingWaits = false
            speaker.play(sound)
        case "response.done":
            responding = false; response = nil
        case "error":
            // Nothing to cancel, most often: it had just finished.
            if response == nil { responding = false }
        default:
            if phase != .idle, heard.take(event), phase != .finishing || heard.unsettled { deliver(heard.text, false) }
        }
    }
}

/// One WebSocket to the helper, on this Mac, with its key.
@MainActor
private final class VoiceLine {
    var onEvent: (JSON) -> Void = { _ in }
    var onClose: () -> Void = {}
    private let socket: URLSessionWebSocketTask
    private static let session = URLSession(configuration: .ephemeral)

    init(port: Int, key: String) {
        var request = URLRequest(url: URL(string: "ws://127.0.0.1:\(port)/v1/realtime")!)
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        socket = Self.session.webSocketTask(with: request)
        socket.maximumMessageSize = 16 << 20
    }

    /// Its first word says whether there's room.
    func open() async -> Bool {
        socket.resume()
        guard let first = try? await next(), first["type"]?.string == "session.created" else { socket.cancel(); return false }
        Task { [weak self] in
            while let event = try? await self?.next() { self?.onEvent(event) }
            self?.onClose()
        }
        return true
    }

    private func next() async throws -> JSON {
        switch try await socket.receive() {
        case .string(let text): return try JSON.parse(text)
        case .data(let data): return try JSON.parse(data)
        @unknown default: return .null
        }
    }

    func send(_ event: JSON) {
        guard let data = try? event.encoded() else { return }
        socket.send(.string(String(decoding: data, as: UTF8.self))) { _ in }
    }

    deinit { socket.cancel() }
}

// MARK: Sound

@MainActor protocol VoiceMicrophone {
    /// Throws what to do about it when it can't be used.
    func allowed() throws
    /// 24 kHz, 16-bit, one channel, as it comes, and how loud it is.
    func start(_ take: @escaping @MainActor (Data, Double) -> Void) throws
    func stop()
}

@MainActor protocol VoiceSpeaker {
    func start() throws
    func play(_ sound: Data)
    var playing: Bool { get }
    func stop()
}

@MainActor private final class Microphone: VoiceMicrophone {
    private var engine: AVAudioEngine?

    func allowed() throws {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { _ in }
            throw VoiceMode.Problem("Allow the microphone, then hold the button to talk.")
        default:
            throw VoiceMode.Problem("\(Flavor.current.appName) can't use the microphone. Turn it on in System Settings → Privacy & Security → Microphone.")
        }
    }

    func start(_ take: @escaping @MainActor (Data, Double) -> Void) throws {
        let engine = AVAudioEngine()
        let format = engine.inputNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0, let taker = Converter(from: format) else {
            throw VoiceMode.Problem("This Mac has no microphone connected.")
        }
        // Called on the sound system's own thread.
        let tap: @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void = { buffer, _ in
            guard let (sound, level) = taker.convert(buffer) else { return }
            DispatchQueue.main.async { MainActor.assumeIsolated { take(sound, level) } }
        }
        engine.inputNode.installTap(onBus: 0, bufferSize: AVAudioFrameCount(format.sampleRate / 20), format: format, block: tap)
        do { try engine.start() } catch {
            engine.inputNode.removeTap(onBus: 0)
            throw VoiceMode.Problem("The microphone didn't start: \(error.localizedDescription)")
        }
        self.engine = engine
    }

    func stop() {
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
    }

    private final class Converter: @unchecked Sendable {
        private let converter: AVAudioConverter
        private let output: AVAudioFormat

        init?(from input: AVAudioFormat) {
            guard let output = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: VoiceMode.rate, channels: 1, interleaved: true),
                  let converter = AVAudioConverter(from: input, to: output) else { return nil }
            self.output = output
            self.converter = converter
        }

        func convert(_ buffer: AVAudioPCMBuffer) -> (Data, Double)? {
            let room = AVAudioFrameCount(Double(buffer.frameLength) * output.sampleRate / buffer.format.sampleRate) + 32
            guard let made = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: room) else { return nil }
            var given = false
            converter.convert(to: made, error: nil) { _, status in
                status.pointee = given ? .noDataNow : .haveData
                defer { given = true }
                return given ? nil : buffer
            }
            let count = Int(made.frameLength)
            guard count > 0, let samples = made.int16ChannelData?[0] else { return nil }
            var sum = 0.0
            for i in 0..<count { let s = Double(samples[i]) / 32768; sum += s * s }
            // Speech is around -45 to -15 dB.
            let decibels = 10 * log10(max(sum / Double(count), 1e-9))
            return (Data(bytes: samples, count: count * 2), min(1, max(0, (decibels + 50) / 35)))
        }
    }
}

@MainActor private final class Speaker: VoiceSpeaker {
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private let format = AVAudioFormat(standardFormatWithSampleRate: VoiceMode.rate, channels: 1)!
    private var queued = 0

    var playing: Bool { queued > 0 }

    func start() throws {
        stop()
        let engine = AVAudioEngine(), player = AVAudioPlayerNode()
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        do { try engine.start() } catch { throw VoiceMode.Problem("The sound didn't start: \(error.localizedDescription)") }
        player.play()
        self.engine = engine; self.player = player
    }

    func play(_ sound: Data) {
        let count = sound.count / 2
        guard let player, count > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)),
              let samples = buffer.floatChannelData?[0] else { return }
        sound.withUnsafeBytes { raw in
            for i in 0..<count { samples[i] = Float(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self))) / 32768 }
        }
        buffer.frameLength = AVAudioFrameCount(count)
        queued += 1
        let done: @Sendable (AVAudioPlayerNodeCompletionCallbackType) -> Void = { [weak self, weak player] _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { if let self, self.player === player { self.queued -= 1 } }
            }
        }
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack, completionHandler: done)
    }

    func stop() {
        let player = self.player
        self.player = nil
        queued = 0
        player?.stop()
        engine?.stop()
        engine = nil
    }
}
