import AVFoundation
import MediaPlayer
import Observation
import UIKit

/// Reads a reply aloud on the phone. The Mac makes the sound, a few sentences at a time, in the same
/// voice as its own Read aloud; when it can't (out of reach, or voice isn't installed there), the
/// iPhone's voice reads the rest. It carries on with the phone locked, with Pause on the Lock Screen.
@MainActor @Observable
final class MobileReader: NSObject {
    static let shared = MobileReader()

    /// The reply being read.
    private(set) var reading: UUID?
    /// Nothing has been heard of it yet.
    private(set) var waiting = false
    private(set) var paused = false
    /// The iPhone's own voice is reading, and why.
    private(set) var ownVoice: String?
    /// The reply that couldn't be read, and why.
    private(set) var problem: (id: UUID, text: String)?

    /// How long the Mac has to answer: it may be waking its voice up.
    @ObservationIgnored var patience: Duration = .seconds(10)
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var player: AVAudioPlayer?
    @ObservationIgnored private var voice: AVSpeechSynthesizer?
    /// The piece being heard has ended.
    @ObservationIgnored private var heard: CheckedContinuation<Void, Never>?
    @ObservationIgnored private var commands: [(MPRemoteCommand, Any)] = []
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var background = UIBackgroundTaskIdentifier.invalid

    typealias Speech = @MainActor (String) async throws -> Data

    /// Reads it, or stops if it's the one being read.
    func toggle(_ id: UUID, text: String, title: String, speech: @escaping Speech) {
        let again = reading == id
        stop()
        guard !again else { return }
        let pieces = SpokenText.pieces(text, first: 140)
        guard !pieces.isEmpty else { problem = (id, "Nothing here to read"); return }
        MobileTalk.shared.cancel()
        reading = id
        waiting = true
        stayAwake(true)
        task = Task { await read(pieces, id: id, title: title, speech: speech) }
    }

    func stop() {
        problem = nil
        guard reading != nil else { return }
        task?.cancel()
        finish()
    }

    func pause(_ on: Bool) {
        guard reading != nil, !waiting, on != paused else { return }
        paused = on
        if on {
            player?.pause()
            voice?.pauseSpeaking(at: .immediate)
        } else {
            try? AVAudioSession.sharedInstance().setActive(true)
            player?.play()
            voice?.continueSpeaking()
        }
        MPNowPlayingInfoCenter.default().playbackState = on ? .paused : .playing
        MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackRate] = on ? 0.0 : 1.0
    }

    private func read(_ pieces: [String], id: UUID, title: String, speech: @escaping Speech) async {
        // Two ahead, so a dropped connection or a lift isn't a gap.
        var made: [Int: Task<Data, Error>] = [:]
        defer { made.values.forEach { $0.cancel() } }
        func make(_ i: Int) { if pieces.indices.contains(i), made[i] == nil { made[i] = Task { try await speech(pieces[i]) } } }
        do {
            try await startSound(title)
            for i in pieces.indices {
                if ownVoice == nil {
                    make(i)
                    do {
                        let sound = try await within(patience, made[i]!)
                        // Only once this one's here: the Mac makes them in turn, and the first is being waited for.
                        make(i + 1); make(i + 2)
                        try Task.checkCancellation()
                        try await play(sound)
                    } catch {
                        try Task.checkCancellation()
                        // One change of voice, not one for every piece.
                        ownVoice = (error as? MobileError)?.message ?? "The Mac didn't answer in time."
                        made.values.forEach { $0.cancel() }
                    }
                }
                if ownVoice != nil { await say(pieces[i]) }
                try Task.checkCancellation()
            }
            finish()
        } catch {
            guard !Task.isCancelled else { return }
            finish()
            problem = (id, error.localizedDescription)
        }
    }

    private func within(_ limit: Duration, _ work: Task<Data, Error>) async throws -> Data {
        let clock = Task { try await Task.sleep(for: limit); work.cancel() }
        defer { clock.cancel() }
        return try await work.value
    }

    private func play(_ sound: Data) async throws {
        let player = try AVAudioPlayer(data: sound)
        player.delegate = self
        guard player.play() else { throw MobileError(message: "The sound didn't play.") }
        self.player = player
        began()
        await withCheckedContinuation { heard = $0 }
        self.player = nil
    }

    private func say(_ words: String) async {
        let voice = self.voice ?? AVSpeechSynthesizer()
        voice.delegate = self
        self.voice = voice
        let utterance = AVSpeechUtterance(string: words)
        utterance.voice = Self.bestVoice
        // Tests run on a Mac somebody's sitting at.
        if ProcessInfo.processInfo.environment["CHATTERBOX_TEST_HOST"] != nil { utterance.volume = 0 }
        began()
        voice.speak(utterance)
        await withCheckedContinuation { heard = $0 }
    }

    /// The nicest one downloaded for your language; without one, the usual.
    private static let bestVoice: AVSpeechSynthesisVoice? = {
        let usual = AVSpeechSynthesisVoice(language: AVSpeechSynthesisVoice.currentLanguageCode())
        let better = AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.language == usual?.language && !$0.voiceTraits.contains(.isNoveltyVoice) && !$0.voiceTraits.contains(.isPersonalVoice) }
            .max { $0.quality.rawValue < $1.quality.rawValue }
        return (better?.quality.rawValue ?? 0) > (usual?.quality.rawValue ?? 0) ? better : usual
    }()

    private func began() {
        waiting = false
        stayAwake(false)
        if paused { player?.pause(); voice?.pauseSpeaking(at: .immediate) }
    }

    private func pieceEnded() {
        // Kept awake between pieces: with the phone locked, a silent app is put to sleep.
        if reading != nil { stayAwake(true) }
        heard?.resume()
        heard = nil
    }

    private func finish() {
        reading = nil; waiting = false; paused = false; ownVoice = nil; task = nil
        player?.stop(); player = nil
        voice?.stopSpeaking(at: .immediate); voice = nil
        heard?.resume(); heard = nil
        commands.forEach { $0.0.removeTarget($0.1) }; commands = []
        observers.forEach(NotificationCenter.default.removeObserver); observers = []
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        MPNowPlayingInfoCenter.default().playbackState = .stopped
        stayAwake(false)
        // Whatever was playing before can go on.
        Task.detached { try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
    }

    private func stayAwake(_ on: Bool) {
        if background != .invalid { UIApplication.shared.endBackgroundTask(background); background = .invalid }
        guard on else { return }
        background = UIApplication.shared.beginBackgroundTask(withName: "Read aloud") { [weak self] in
            MainActor.assumeIsolated { self?.stayAwake(false) }
        }
    }

    private func startSound(_ title: String) async throws {
        // Slow enough to be felt on the main thread.
        try await Task.detached {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .spokenAudio)
            try session.setActive(true)
        }.value
        try Task.checkCancellation()
        let center = MPRemoteCommandCenter.shared()
        func on(_ command: MPRemoteCommand, _ act: @escaping @MainActor (MobileReader) -> Void) {
            commands.append((command, command.addTarget { [weak self] _ in
                Task { @MainActor in if let self { act(self) } }
                return .success
            }))
        }
        on(center.playCommand) { $0.pause(false) }
        on(center.pauseCommand) { $0.pause(true) }
        on(center.togglePlayPauseCommand) { $0.pause(!$0.paused) }
        on(center.stopCommand) { $0.stop() }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [MPMediaItemPropertyTitle: title, MPMediaItemPropertyArtist: Flavor.current.appName,
                                                          MPNowPlayingInfoPropertyIsLiveStream: true, MPNowPlayingInfoPropertyPlaybackRate: 1.0]
        MPNowPlayingInfoCenter.default().playbackState = .playing
        let notes = NotificationCenter.default
        // A call, or Siri: wait, and go on after.
        observers.append(notes.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            let began = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt == AVAudioSession.InterruptionType.began.rawValue
            let resume = AVAudioSession.InterruptionOptions(rawValue: note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0).contains(.shouldResume)
            MainActor.assumeIsolated { if began { self?.pause(true) } else if resume { self?.pause(false) } }
        })
        // Headphones came out: never carry on out loud.
        observers.append(notes.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] note in
            guard note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue else { return }
            MainActor.assumeIsolated { self?.pause(true) }
        })
    }
}

extension MobileReader: AVAudioPlayerDelegate, AVSpeechSynthesizerDelegate {
    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let ended = ObjectIdentifier(player)
        Task { @MainActor in if let now = self.player, ObjectIdentifier(now) == ended { pieceEnded() } }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let ended = ObjectIdentifier(synthesizer)
        Task { @MainActor in if let now = self.voice, ObjectIdentifier(now) == ended { pieceEnded() } }
    }
}

extension MobileStore {
    /// A few sentences in the Mac's voice.
    func speech(_ words: String) async throws -> Data {
        try await rawReadBatch("/v1/voice/speech", body: JSONEncoder().encode(Companion.SpeechRequest(text: words)))
    }
}
