import Foundation
import CryptoKit

/// A candidate belongs to a tool call in one session. Never attribute changes
/// from an ambient directory scan to every thread sharing the same workspace.
struct ContextEditTracker {
    struct Candidate {
        let path: String
        let before: Data?
        let explicitEdit: Bool
    }
    var pending: [String: [Candidate]] = [:]
    var originals: [String: Data] = [:]

    static func isGuide(_ path: String) -> Bool {
        path.replacingOccurrences(of: "\\", with: "/").split(separator: "/").last?.lowercased() == "context.md"
    }

    static func snapshot(_ path: String) -> Data? {
        let limit = 256 * 1024
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              attrs[.type] as? FileAttributeType == .typeRegular,
              let size = attrs[.size] as? NSNumber, size.intValue <= limit,
              let file = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? file.close() }
        guard let data = try? file.read(upToCount: limit + 1) ?? Data(), data.count <= limit else { return nil }
        return data
    }

    private static let shellPrefixRegex = try? NSRegularExpression(pattern: #"^/bin/(?:z|ba)?sh -lc ['"]"#)
    private static let readOnlyCommandRegex = try? NSRegularExpression(pattern: #"^\s*(?:cat|head|tail|less|rg|grep|wc|ls|stat|diff)\s"#)
    private static let contextPathRegex = try? NSRegularExpression(
        pattern: #"(?i)(?:"([^"\n]*?context\.md)"|'([^'\n]*?context\.md)'|(?:^|[\s><=(])([^\s'";|&()<>]*context\.md)(?=$|[\s'";|&()<>]))"#
    )

    /// Shell commands have no structured edit receipt. Require a literal
    /// guide path and verify a content change after successful completion.
    static func shellPaths(_ command: String) -> [String] {
        guard command.localizedCaseInsensitiveContains("context.md") else { return [] }
        // The outer quotes in a Codex shell invocation delimit the whole
        // command, not a file name. Keep inner quotes for paths with spaces.
        var stripped = command
        if let prefix = shellPrefixRegex,
           let m = prefix.firstMatch(in: stripped, range: NSRange(stripped.startIndex..., in: stripped)),
           let r = Range(m.range, in: stripped) {
            stripped.removeSubrange(r)
        }
        if let ro = readOnlyCommandRegex,
           ro.firstMatch(in: stripped, range: NSRange(stripped.startIndex..., in: stripped)) != nil,
           !stripped.contains(where: { ">|;&\n".contains($0) }) { return [] }
        guard let regex = contextPathRegex else { return [] }
        return regex.matches(in: stripped, range: NSRange(stripped.startIndex..., in: stripped)).compactMap { match in
            for index in 1..<match.numberOfRanges {
                if let range = Range(match.range(at: index), in: stripped) { return String(stripped[range]) }
            }
            return nil
        }
    }

    /// Summarize only line counts. The file contents never enter the transcript.
    static func lineSummary(_ before: Data, _ after: Data) -> String? {
        guard let old = String(data: before, encoding: .utf8), let new = String(data: after, encoding: .utf8) else { return nil }
        var counts: [Substring: Int] = [:]
        func lines(_ text: String) -> [Substring] {
            var result = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            if result.last?.isEmpty == true { result.removeLast() }
            return result
        }
        for line in lines(old) { counts[line, default: 0] -= 1 }
        for line in lines(new) { counts[line, default: 0] += 1 }
        let added = counts.values.reduce(0) { $0 + max(0, $1) }
        let removed = counts.values.reduce(0) { $0 + max(0, -$1) }
        guard added + removed > 0 else { return nil }
        return [added > 0 ? "+\(added)" : nil, removed > 0 ? "−\(removed)" : nil].compactMap { $0 }.joined(separator: "  ")
    }
}

extension ChatSession {
    func trackContextEdit(_ call: String, paths: [String] = [], command: String? = nil, cwd: String? = nil) {
        let candidates = paths + (command.map(ContextEditTracker.shellPaths) ?? [])
        for raw in candidates.filter(ContextEditTracker.isGuide).prefix(8) {
            let path = contextEditPath(raw, cwd: cwd)
            if contextEdits.pending[call]?.contains(where: { $0.path == path }) == true { continue }
            let before = runMachine == nil ? ContextEditTracker.snapshot(path) : nil
            contextEdits.pending[call, default: []].append(.init(path: path, before: before, explicitEdit: paths.contains(raw)))
        }
    }

    private func contextEditPath(_ raw: String, cwd: String?) -> String {
        let path = raw.replacingOccurrences(of: "\\", with: "/")
        if runMachine != nil { return path }
        let base = URL(fileURLWithPath: cwd ?? workingFolder, isDirectory: true)
        return URL(fileURLWithPath: (path as NSString).expandingTildeInPath, relativeTo: base).standardizedFileURL.path
    }

    func finishContextEdit(_ call: String, success: Bool, paths: [String] = []) {
        var candidates = contextEdits.pending.removeValue(forKey: call) ?? []
        guard success else { return }
        // Some providers deliver a completed edit with no corresponding start.
        for raw in paths.filter(ContextEditTracker.isGuide) {
            let path = contextEditPath(raw, cwd: nil)
            if !candidates.contains(where: { $0.path == path }) {
                candidates.append(.init(path: path, before: nil, explicitEdit: true))
            }
        }
        for candidate in candidates {
            let path = candidate.path
            let after = runMachine == nil ? ContextEditTracker.snapshot(path) : nil
            if let before = candidate.before, let after {
                guard before != after else { continue }
            } else if !candidate.explicitEdit {
                continue
            }
            let folder = (path as NSString).deletingLastPathComponent
            let label = (folder as NSString).lastPathComponent.components(separatedBy: .newlines).joined(separator: " ")
            var caption = String(label.prefix(100))
            if let before = candidate.before, let after {
                let original = contextEdits.originals[path] ?? before
                contextEdits.originals[path] = original
                if let stats = ContextEditTracker.lineSummary(original, after) { caption += " · " + stats }
            }
            let text = "CONTEXT.md updated\n" + caption
            let key = ContextEdit.marker + ":" + SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined()
            ensureHistory()
            let start = record.items.lastIndex(where: { $0.kind == .user && !$0.steered && $0.queued != true }) ?? 0
            if let existing = record.items[start...].lastIndex(where: { $0.kind == .notice && $0.detail == key }) {
                // A replayed completion with no start should not erase the counts.
                if candidate.before != nil { record.items[existing].text = text }
            } else {
                appendItem(DisplayItem(kind: .notice, text: text, detail: key))
            }
        }
    }
}

extension DisplayItem {
    var isContextEdit: Bool { kind == .notice && detail?.hasPrefix(ContextEdit.marker + ":") == true }
}
