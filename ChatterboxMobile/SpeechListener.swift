import AVFoundation
import Speech

/// Turns speech into words on the device, with Apple's recognizer. Sound can be handed over from the
/// first moment: it waits while the recognizer gets ready, so the first words aren't lost.
@available(iOS 26, macOS 26, *)
@MainActor final class SpeechListener {
    enum Problem: LocalizedError {
        case language, downloading
        var errorDescription: String? {
            switch self {
            case .language: "Talking isn't available in this phone's language."
            case .downloading: "The phone is still getting speech ready. Try again in a minute."
            }
        }
    }

    nonisolated static var available: Bool { SpeechTranscriber.isAvailable }

    /// Everything heard so far, each time it changes.
    var onWords: (String) -> Void = { _ in }
    private var settled = ""
    private var guess = ""
    private let sound: AsyncStream<Sound>.Continuation
    private var listening: Task<Void, Error>?
    private var problem: Error?

    private struct Sound: @unchecked Sendable { let buffer: AVAudioPCMBuffer }

    /// Hands over sound; any thread.
    let take: @Sendable (AVAudioPCMBuffer) -> Void

    init(locale: Locale = .current) {
        let (stream, sound) = AsyncStream.makeStream(of: Sound.self)
        self.sound = sound
        take = { sound.yield(Sound(buffer: $0)) }
        listening = Task { [weak self] in try await Self.listen(to: stream, locale: locale) { self?.took($0, final: $1) } }
    }

    private func took(_ words: String, final: Bool) {
        if final { settled += words; guess = "" } else { guess = words }
        onWords(text)
    }

    private var text: String { (settled + guess).trimmingCharacters(in: .whitespacesAndNewlines) }

    /// No more sound: the last words, once they're settled.
    func finish() async throws -> String {
        sound.finish()
        let listening = listening
        // Long enough to settle; not for the whole of a first download.
        let clock = Task { try await Task.sleep(for: .seconds(8)); listening?.cancel() }
        defer { clock.cancel() }
        do { try await listening?.value } catch {
            if text.isEmpty { throw error is CancellationError ? Problem.downloading : error }
        }
        return text
    }

    func cancel() {
        onWords = { _ in }
        sound.finish()
        listening?.cancel()
    }

    private static func listen(to stream: AsyncStream<Sound>, locale: Locale, took: @escaping @MainActor (String, Bool) -> Void) async throws {
        var language = await SpeechTranscriber.supportedLocale(equivalentTo: locale)
        if language == nil, locale.language.languageCode == "en" { language = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "en_US")) }
        guard let language else { throw Problem.language }
        let transcriber = SpeechTranscriber(locale: language, preset: .progressiveTranscription)
        try await ready(transcriber)
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else { throw Problem.language }
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let words = Task {
            for try await result in transcriber.results { took(String(result.text.characters), result.isFinal) }
        }
        do {
            let converter = Converter(to: format)
            let input = stream.compactMap { converter.convert($0.buffer).map { AnalyzerInput(buffer: $0) } }
            let last = try await analyzer.analyzeSequence(input)
            guard let last else {
                // No sound came at all, so there are no results to wait for.
                words.cancel()
                return await analyzer.cancelAndFinishNow()
            }
            try await analyzer.finalizeAndFinish(through: last)
            try await withTaskCancellationHandler { try await words.value } onCancel: { words.cancel() }
        } catch {
            words.cancel()
            await analyzer.cancelAndFinishNow()
            throw error
        }
    }

    /// The language's speech files, fetched by the system the first time. Letting go doesn't stop that.
    private static var fetching: Task<Void, Never>?
    private static var fetched: Result<Void, Error>?
    private static func ready(_ transcriber: SpeechTranscriber) async throws {
        if case .success = fetched { return }
        if fetching == nil {
            fetched = nil
            fetching = Task {
                do {
                    try await AssetInventory.assetInstallationRequest(supporting: [transcriber])?.downloadAndInstall()
                    fetched = .success(())
                } catch { fetched = .failure(error) }
                fetching = nil
            }
        }
        while fetched == nil { try await Task.sleep(for: .milliseconds(20)) }
        try fetched?.get()
    }

    private final class Converter: @unchecked Sendable {
        private let format: AVAudioFormat
        private var converter: AVAudioConverter?

        init(to format: AVAudioFormat) { self.format = format }

        func convert(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
            if buffer.format == format { return buffer }
            // Headphones can change the microphone part way.
            if converter?.inputFormat != buffer.format {
                converter = AVAudioConverter(from: buffer.format, to: format)
                converter?.primeMethod = .none
            }
            let room = AVAudioFrameCount(Double(buffer.frameLength) * format.sampleRate / buffer.format.sampleRate) + 32
            guard let converter, let made = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: room) else { return nil }
            var given = false
            converter.convert(to: made, error: nil) { _, status in
                status.pointee = given ? .noDataNow : .haveData
                defer { given = true }
                return given ? nil : buffer
            }
            return made.frameLength > 0 ? made : nil
        }
    }
}
