import Foundation

/// What was heard since the microphone button went down. The voice helper hands over a piece each time
/// you pause, guessing at it as you speak and then settling it; a pause isn't the end of the message.
struct HeardWords {
    private var order: [String] = []
    private var words: [String: String] = [:]
    private var open: Set<String> = []

    var text: String {
        order.compactMap { words[$0]?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.joined(separator: " ")
    }
    /// Something was heard that isn't settled yet.
    var unsettled: Bool { !open.isEmpty }
    var started: Bool { !order.isEmpty }

    /// True when the words changed.
    mutating func take(_ event: JSON) -> Bool {
        guard let type = event["type"]?.string, let item = event["item_id"]?.string else { return false }
        func begin() { if !order.contains(item) { order.append(item) } }
        switch type {
        case "input_audio_buffer.speech_started":
            begin(); open.insert(item)
            return false
        case "conversation.item.input_audio_transcription.delta":
            begin()
            words[item, default: ""] += event["delta"]?.string ?? ""
            return true
        case "conversation.item.input_audio_transcription.completed":
            begin(); open.remove(item)
            words[item] = event["transcript"]?.string ?? ""
            return true
        case "conversation.item.input_audio_transcription.failed":
            open.remove(item)
            return false
        default:
            return false
        }
    }
}
