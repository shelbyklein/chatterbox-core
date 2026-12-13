import Foundation

/// A transcript row: one item, or (with grouping on, Settings → Appearance) a run of steps
/// between your message and the reply (tools, notes, thinking) collapsed into one row.
enum TranscriptRow: Identifiable, Equatable {
    case item(DisplayItem)
    case steps([DisplayItem], seconds: Int?, active: Bool)

    var id: UUID {
        switch self {
        case .item(let item): item.id
        case .steps(let steps, _, _): steps[0].id
        }
    }
}

/// Turns a chat's items into transcript rows. `page` works from the end of the history, so a
/// long chat isn't walked in full on every render (each streamed token re-renders); `rows`
/// is the whole history, the same way.
struct TranscriptPaging {
    var showThinking: Bool
    var groupSteps: Bool
    var isRunning: Bool
    /// Notes the agent is writing in the current turn, shown as they are rather than grouped.
    var liveNotes: Set<UUID> = []

    func isHidden(_ item: DisplayItem) -> Bool {
        (!showThinking && item.kind == .thought) || (item.kind == .user && item.queued == true)
    }

    func isStep(_ item: DisplayItem) -> Bool {
        guard groupSteps else { return false }
        switch item.kind {
        case .tool, .thought, .notice: return true
        case .assistant: return item.phase == .commentary && !liveNotes.contains(item.id)
        default: return false
        }
    }

    /// Every row, oldest first.
    func rows(_ items: [DisplayItem]) -> [TranscriptRow] {
        group(items.filter { !isHidden($0) })
    }

    /// The newest `limit` rows, the index of the first item they draw from, and whether any
    /// shown items come before it.
    func page(_ items: [DisplayItem], limit: Int) -> (rows: [TranscriptRow], start: Int, hasEarlier: Bool) {
        // Walk back counting rows as grouping makes them: a run of steps is always one row.
        var count = 0, inRun = false, start = items.count
        var index = items.count - 1
        while index >= 0 && count < limit {
            let item = items[index]
            if !isHidden(item) {
                if isStep(item) {
                    if !inRun { inRun = true; count += 1 }
                } else {
                    inRun = false
                    count += 1
                }
            }
            start = index
            index -= 1
        }
        // Stopped partway into a run of steps: the whole run is that one row.
        while inRun, start > 0, isHidden(items[start - 1]) || isStep(items[start - 1]) { start -= 1 }
        var rows = rows(Array(items[start...]))
        if rows.count > limit { rows = Array(rows.suffix(limit)) }
        let hasEarlier = items[..<start].contains { !isHidden($0) }
        return (rows, start, hasEarlier)
    }

    /// True for a non-queued, non-automatic user prompt that begins a prompt/response turn.
    static func isTurnPrompt(_ item: DisplayItem) -> Bool {
        item.kind == .user && item.queued != true && item.automatic != true
    }

    /// Trailing files and notices belong below the answer. An unanswered
    /// prompt ends the search so we never jump back into an older turn.
    static func finalReplyID(in items: [DisplayItem]) -> UUID? {
        for item in items.reversed() {
            if item.kind == .user && item.queued != true { break }
            if item.kind == .assistant && item.phase == .final &&
                (!item.text.isEmpty || item.attachments?.isEmpty == false) {
                return item.id
            }
        }
        return nil
    }

    /// Finds the start index of the turn prompt immediately before `beforeIndex` in `items`.
    static func previousTurnStart(in items: [DisplayItem], before beforeIndex: Int) -> Int? {
        guard beforeIndex > 0 else { return nil }
        var i = min(beforeIndex, items.count) - 1
        while i >= 0 {
            if isTurnPrompt(items[i]) { return i }
            i -= 1
        }
        return nil
    }

    /// Every row from `startIndex` (inclusive) to the end of `items`.
    func page(_ items: [DisplayItem], from startIndex: Int) -> (rows: [TranscriptRow], start: Int, hasEarlier: Bool) {
        let clamped = max(0, min(startIndex, items.count))
        let rows = rows(Array(items[clamped...]))
        let hasEarlier = items[..<clamped].contains { !isHidden($0) }
        return (rows, clamped, hasEarlier)
    }

    /// Initial tail page aligned to a clean user-prompt boundary so opening a session doesn't cut
    /// a prompt/response in half when a full newer turn is already loaded.
    func turnAlignedInitialPage(_ items: [DisplayItem], limit: Int, hasEarlierHistory: Bool = false) -> (rows: [TranscriptRow], start: Int, hasEarlier: Bool) {
        let raw = page(items, limit: limit)
        guard (raw.start > 0 || hasEarlierHistory), raw.start < items.count, !Self.isTurnPrompt(items[raw.start]) else {
            return raw
        }
        // If there is already a full turn inside `raw`, snap forward to its prompt so no partial turn sits at the top.
        if let firstPromptInRaw = items[raw.start...].firstIndex(where: Self.isTurnPrompt) {
            // Never snap forward to a brand-new prompt that has no final reply yet — keep the
            // preceding turn (or at least its response) visible on-screen above the new prompt.
            let hasFinalReplyAfter = items[(firstPromptInRaw + 1)...].contains {
                $0.kind == .assistant && $0.phase == .final
            }
            if !hasFinalReplyAfter {
                if let prevPrompt = Self.previousTurnStart(in: items, before: firstPromptInRaw) {
                    return page(items, from: prevPrompt)
                }
                if let prevReply = items[raw.start..<firstPromptInRaw].lastIndex(where: { $0.kind == .assistant }) {
                    return page(items, from: prevReply)
                }
            }
            return page(items, from: firstPromptInRaw)
        }
        // Otherwise the latest turn itself spans more than `limit` rows; include its prompt if already loaded.
        if let latestPrompt = Self.previousTurnStart(in: items, before: raw.start) {
            return page(items, from: latestPrompt)
        }
        return raw
    }

    private func group(_ items: [DisplayItem]) -> [TranscriptRow] {
        guard groupSteps else { return items.map(TranscriptRow.item) }
        var rows: [TranscriptRow] = []
        var run: [DisplayItem] = []
        func flush(before next: DisplayItem?) {
            defer { run = [] }
            guard !run.isEmpty else { return }
            // A lone step stays as it is; the reply after a run knows how long it took.
            if run.count == 1 { rows.append(.item(run[0])); return }
            rows.append(.steps(run, seconds: next?.workedSeconds, active: next == nil && isRunning))
        }
        for item in items {
            if isStep(item) { run.append(item) } else { flush(before: item); rows.append(.item(item)) }
        }
        flush(before: nil)
        return rows
    }
}
