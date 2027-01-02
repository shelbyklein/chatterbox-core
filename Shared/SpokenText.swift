import Foundation

/// A reply as you'd read it out: no Markdown, no code, and names a voice can say.
enum SpokenText {
    /// In order, each short enough that Stop is never far off. `first` is the length of the first one,
    /// where it has to be made whole before it can be heard.
    static func pieces(_ markdown: String, limit most: Int = 450, first: Int? = nil) -> [String] {
        var pieces: [String] = []
        /// For the piece being put together now, after `finished` whole ones.
        func limit(_ finished: Int) -> Int { finished == 0 ? first ?? most : most }
        for paragraph in paragraphs(markdown) {
            if var last = pieces.last, last.count + paragraph.count < limit(pieces.count - 1) {
                last += " " + paragraph
                pieces[pieces.count - 1] = last
                continue
            }
            var current = ""
            paragraph.enumerateSubstrings(in: paragraph.startIndex..., options: .bySentences) { sentence, _, _, _ in
                guard let sentence else { return }
                if !current.isEmpty, current.count + sentence.count > limit(pieces.count) { pieces.append(current.trimmingCharacters(in: .whitespaces)); current = "" }
                current += sentence
            }
            if !current.isEmpty { pieces.append(current.trimmingCharacters(in: .whitespaces)) }
        }
        return pieces.filter { $0.contains(where: \.isLetter) || $0.contains(where: \.isNumber) }
    }

    /// The message box with these words after what was in it. Spoken words are only ever words: at the
    /// start of a message "!" would run a command in the shell, and "/" would pick one.
    static func adding(_ spoken: String, to draft: String) -> String {
        var spoken = spoken.trimmingCharacters(in: .whitespacesAndNewlines)
        let draftIsEmpty = draft.allSatisfy(\.isWhitespace)
        if draftIsEmpty {
            spoken = String(spoken.drop { $0.isWhitespace || "!/！／".contains($0) })
        }
        if spoken.isEmpty { return draft }
        if draftIsEmpty { return spoken }
        return draft + (draft.last?.isWhitespace == true ? "" : " ") + spoken
    }

    private static func paragraphs(_ markdown: String) -> [String] {
        var out: [String] = [], fence: String?, table = false
        for raw in markdown.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if let open = fence {
                if line.hasPrefix(open), line.allSatisfy({ $0 == open.first }) { fence = nil }
                continue
            }
            if line.hasPrefix("```") || line.hasPrefix("~~~") {
                fence = String(line.prefix { $0 == line.first })
                let kind = line.drop { $0 == line.first }.lowercased().trimmingCharacters(in: .whitespaces)
                switch kind {
                case "actions": break
                case "a2ui": out.append("There's a card on screen.")
                case "html", "svg": out.append("There's a preview on screen.")
                case "draft": out.append("There's a draft on screen.")
                default: out.append("There's some code on screen.")
                }
                continue
            }
            if line.hasPrefix("|") {
                if !table { out.append("There's a table on screen.") }
                table = true
                continue
            }
            table = false
            var text = line.replacing(#/^(#{1,6}\s+|>\s*|[-*+]\s+(\[[ xX]\]\s+)?)+/#, with: "")
            if text.isEmpty || text.allSatisfy({ "-*_=".contains($0) }) { continue }
            text = say(text)
            guard let last = text.last else { continue }
            if !".!?:;…,\"”’)".contains(last) { text += "." }
            out.append(text)
        }
        return out
    }

    /// One line, said aloud.
    static func say(_ line: String) -> String {
        var text = line
        text = text.replacing(#/!\[([^\]]*)\]\([^)]*\)/#) { $0.1.isEmpty ? "a picture" : "a picture, \($0.1)," }
        text = text.replacing(#/\[([^\]]+)\]\([^)]*\)/#) { String($0.1) }
        text = text.replacing(#/`+([^`]+)`+/#) { code(String($0.1)) }
        text = text.replacing(#/<?https?:\/\/[^\s>)]+>?/#, with: "a link")
        text = text.replacing(#/(^|[\s(])((?:~|\.{1,2})?\/(?:[\w.@+-]+\/)+[\w.@+-]*)/#) { "\($0.1)\(code(String($0.2)))" }
        text = text.replacing(#/\b[\w-]+\.(?:swift|sh|py|js|ts|tsx|json|md|yml|yaml|html|css|txt|png|jpg|pdf|plist)\b/#) { code(String($0.0)) }
        text = text.replacing(#/\*\*|__|~~/#, with: "")
        text = text.replacing(#/(^|[\s(])[*_]([^*_]+)[*_](?=$|[\s.,;:!?)])/#) { "\($0.1)\($0.2)" }
        text = text.replacing(#/\s*(?:→|⇒|->)\s*/#, with: ", then ")
        text = text.replacing(#/~(?=\d)/#, with: "about ")
        for (sign, word) in ["⌘": "Command ", "⇧": "Shift ", "⌥": "Option ", "⌃": "Control ", "✅": "", "&": " and "] {
            text = text.replacingOccurrences(of: sign, with: word)
        }
        text.removeAll { c in c.unicodeScalars.contains { $0.properties.isEmojiPresentation || $0.value == 0xFE0F } }
        return text.replacing(#/\s{2,}/#, with: " ").trimmingCharacters(in: .whitespaces)
    }

    private static let endings = ["sh": "S H", "py": "pie", "js": "J S", "ts": "T S", "tsx": "T S X", "json": "jason", "md": "M D", "yml": "yaml",
                                  "html": "H T M L", "css": "C S S", "txt": "text", "png": "P N G", "jpg": "jay peg", "pdf": "P D F", "plist": "P list"]

    /// `ChatDetailView.swift` is "Chat Detail View dot swift"; a path is its last part.
    static func code(_ code: String) -> String {
        var name = code.trimmingCharacters(in: .whitespaces)
        if name.count > 60 || name.contains(where: { "{}|<>$;=\\".contains($0) }) { return "some code" }
        if !name.contains(" "), name.contains("/") {
            name = name.split(separator: "/").last.map(String.init) ?? "a folder"
        }
        var ending = ""
        if let dot = name.lastIndex(of: "."), dot != name.startIndex {
            let after = String(name[name.index(after: dot)...])
            if (1...6).contains(after.count), after.first?.isLetter == true, after.allSatisfy({ $0.isLetter || $0.isNumber }) {
                ending = " dot " + (endings[after.lowercased()] ?? after)
                name = String(name[..<dot])
            }
        }
        name = name.replacing(#/([a-z0-9])([A-Z])/#) { "\($0.1) \($0.2)" }
        name = name.replacing(#/([A-Z]+)([A-Z][a-z])/#) { "\($0.1) \($0.2)" }
        name = name.replacing(#/[_\-.()\[\]:@#*]+/#, with: " ").replacing(#/\s{2,}/#, with: " ").trimmingCharacters(in: .whitespaces)
        return name + ending
    }
}
