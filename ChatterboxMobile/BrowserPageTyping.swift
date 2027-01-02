import CoreGraphics
import Foundation
import Observation

/// One thing typed on the page.
enum PageStroke: Equatable {
    /// A key press, which the page's own shortcuts and games see too.
    case key(String, code: String, vk: Int, text: String?, shift: Bool)
    /// Text no single key makes: a dictated phrase, a filled-in password, an emoji.
    case text(String)

    static let backspace = PageStroke.key("Backspace", code: "Backspace", vk: 8, text: nil, shift: false)
    static let enter = PageStroke.key("Enter", code: "Enter", vk: 13, text: nil, shift: false)
    static let left = PageStroke.key("ArrowLeft", code: "ArrowLeft", vk: 37, text: nil, shift: false)
    static let up = PageStroke.key("ArrowUp", code: "ArrowUp", vk: 38, text: nil, shift: false)
    static let right = PageStroke.key("ArrowRight", code: "ArrowRight", vk: 39, text: nil, shift: false)
    static let down = PageStroke.key("ArrowDown", code: "ArrowDown", vk: 40, text: nil, shift: false)

    /// The key that types this on a US keyboard, or plain text when there isn't one.
    static func typing(_ text: String) -> PageStroke {
        let text = text.precomposedStringWithCanonicalMapping
        guard text.unicodeScalars.count == 1, let c = text.first, c.isASCII, let ascii = c.asciiValue else { return .text(text) }
        switch c {
        case "a"..."z", "A"..."Z":
            let upper = c.uppercased()
            return .key(text, code: "Key" + upper, vk: Int(upper.utf8.first!), text: text, shift: c.isUppercase)
        case "0"..."9":
            return .key(text, code: "Digit" + text, vk: Int(ascii), text: text, shift: false)
        case " ":
            return .key(" ", code: "Space", vk: 32, text: " ", shift: false)
        default:
            if let digit = Array(")!@#$%^&*(").firstIndex(of: c) {
                return .key(text, code: "Digit\(digit)", vk: 48 + digit, text: text, shift: true)
            }
            for (code, vk, plain, shifted) in symbols where c == plain || c == shifted {
                return .key(text, code: code, vk: vk, text: text, shift: c == shifted)
            }
            return .text(text)
        }
    }

    private static let symbols: [(String, Int, Character, Character)] = [
        ("Semicolon", 186, ";", ":"), ("Equal", 187, "=", "+"), ("Comma", 188, ",", "<"),
        ("Minus", 189, "-", "_"), ("Period", 190, ".", ">"), ("Slash", 191, "/", "?"),
        ("Backquote", 192, "`", "~"), ("BracketLeft", 219, "[", "{"), ("Backslash", 220, "\\", "|"),
        ("BracketRight", 221, "]", "}"), ("Quote", 222, "'", "\""),
    ]
}

/// Typing on iOS's own keyboard, straight onto the page. iOS needs a text field to type into, and
/// rewrites what's in it (dictation, double-space for a period), so the field keeps what was typed
/// since the page's cursor was last put somewhere, and the page gets the difference each time.
@MainActor
@Observable
final class BrowserPageTyping {
    /// Dictated words iOS is still changing, not on the page yet.
    private(set) var preview: String?

    @ObservationIgnored var send: (PageStroke) -> Void = { _ in }
    /// Empties the field.
    @ObservationIgnored var clearField: () -> Void = {}

    /// What the page has, and what the field has.
    @ObservationIgnored private var sent: [Character] = []
    @ObservationIgnored private var seen: [Character] = []
    @ObservationIgnored private var waiting: Task<Void, Never>?
    @ObservationIgnored private let settle: Duration
    @ObservationIgnored private var slideFrom: CGPoint?

    init(settle: Duration = .milliseconds(250)) { self.settle = settle }

    /// The field's text changed. A letter or a deletion goes at once; more than that in one go is
    /// dictation or AutoFill, which goes once it has stopped changing.
    func changed(_ text: String) {
        let now = Array(text)
        let same = Self.common(seen, now)
        let removed = seen.count - same, added = now.count - same
        seen = now
        guard added > 1 || (waiting != nil && removed > 1) else { return flush() }
        // Shown from its second change on: a filled-in password comes in one, and never is.
        if waiting != nil {
            let pending = String(now[Self.common(sent, now)...])
            preview = pending.isEmpty ? nil : pending
        }
        waiting?.cancel()
        waiting = Task { [weak self, settle] in
            try? await Task.sleep(for: settle)
            guard !Task.isCancelled else { return }
            self?.flush()
        }
    }

    /// Everything typed so far goes to the page.
    func flush() {
        waiting?.cancel(); waiting = nil
        if preview != nil { preview = nil }
        let same = Self.common(sent, seen)
        let removed = sent.count - same, added = String(seen[same...])
        sent = seen
        for _ in 0..<removed { send(.backspace) }
        if !added.isEmpty { send(.typing(added)) }
    }

    /// The page's cursor is about to be somewhere else: what's typed next has nothing to do with this.
    func reset() {
        flush()
        forget()
    }

    /// The same without sending: another tab is showing, and these words weren't for it.
    func forget() {
        waiting?.cancel(); waiting = nil
        if preview != nil { preview = nil }
        sent = []; seen = []
        clearField()
    }

    /// Delete with nothing left in the field: it's the page's own text that goes.
    func deleteOnPage() {
        flush()
        send(.backspace)
    }

    func press(_ stroke: PageStroke) {
        reset()
        send(stroke)
    }

    // MARK: Sliding on the space bar moves the page's cursor

    private static let character: CGFloat = 9, line: CGFloat = 22

    func slideBegan(at point: CGPoint) {
        reset()
        slideFrom = point
    }

    func slid(to point: CGPoint) {
        guard var from = slideFrom else { return }
        let columns = Int((point.x - from.x) / Self.character), rows = Int((point.y - from.y) / Self.line)
        from.x += CGFloat(columns) * Self.character; from.y += CGFloat(rows) * Self.line
        slideFrom = from
        for _ in 0..<abs(rows) { send(rows < 0 ? .up : .down) }
        for _ in 0..<abs(columns) { send(columns < 0 ? .left : .right) }
    }

    func slideEnded() { slideFrom = nil }

    private static func common(_ a: [Character], _ b: [Character]) -> Int {
        var i = 0
        while i < a.count, i < b.count, a[i] == b[i] { i += 1 }
        return i
    }
}
