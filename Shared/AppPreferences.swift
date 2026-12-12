import Foundation

/// Native fixtures use an explicit preference suite, never either installed app's domain.
/// Existing unit harnesses retain their volatile standard-defaults injection.
/// Chatterbox Dev's service keeps a suite of its own (the real one's is its standard domain,
/// "chatterboxd"); the Dev app's standard domain is already its own (its bundle id).
enum AppPreferences {
    static let defaults:UserDefaults={
        if let suite=ProcessInfo.processInfo.environment["CHATTERBOX_PREFERENCES_SUITE"] {return UserDefaults(suiteName:suite)!}
        #if CHATTERBOX_HEADLESS
        if let suite=Flavor.current.servicePreferencesSuite {return UserDefaults(suiteName:suite)!}
        #endif
        return .standard
    }()
}

/// Visual countdown style for a prompt waiting out the send delay.
enum SendDelayStyle: String, CaseIterable, Identifiable {
    case loadingBar
    case fadeIn
    case traceBorder
    case grow
    case steady

    var id: String { rawValue }

    var label: String {
        switch self {
        case .loadingBar: "Loading bar"
        case .fadeIn: "Fade in (10% → 100%)"
        case .traceBorder: "Trace border & fill"
        case .grow: "Grow to size"
        case .steady: "Steady (50%)"
        }
    }

    var shortLabel: String {
        switch self {
        case .loadingBar: "Loading bar"
        case .fadeIn: "Fade in"
        case .traceBorder: "Trace border"
        case .grow: "Grow"
        case .steady: "Steady"
        }
    }

    var summary: String {
        switch self {
        case .loadingBar: "A fluid wave fills the bubble left to right with a subtle glow on send."
        case .fadeIn: "Rises into focus from 10% to 100% opacity as it's ready."
        case .traceBorder: "Traces the border while the bubble gradually fills in, then finishes bright."
        case .grow: "Eases out to 102% size and saturation, then bounces cleanly into place."
        case .steady: "Holds steady at 50% opacity until sent."
        }
    }
}

/// Optional delay before a submitted prompt actually leaves the device, so quick corrections can
/// be appended from the message box or recalled to edit.
enum SendDelayPreference {
    static let enabledKey = "sendDelayEnabled"
    static let secondsKey = "sendDelaySeconds"
    static let styleKey = "sendDelayStyle"
    static let defaultSeconds = 5
    static let defaultStyle: SendDelayStyle = .loadingBar
    static let range = 1...30

    static var isEnabled: Bool { AppPreferences.defaults.bool(forKey: enabledKey) }
    static var seconds: Int {
        let raw = AppPreferences.defaults.object(forKey: secondsKey) as? Int ?? defaultSeconds
        return min(max(raw, range.lowerBound), range.upperBound)
    }
    static var style: SendDelayStyle {
        AppPreferences.defaults.string(forKey: styleKey).flatMap(SendDelayStyle.init(rawValue:)) ?? defaultStyle
    }

    static func style(for rawValue: String) -> SendDelayStyle {
        SendDelayStyle(rawValue: rawValue) ?? defaultStyle
    }

    static func combine(_ first: String, with second: String) -> String {
        let a = first.trimmingCharacters(in: .whitespacesAndNewlines)
        let b = second.trimmingCharacters(in: .whitespacesAndNewlines)
        if a.isEmpty { return b }
        if b.isEmpty { return a }
        return a + "\n\n" + b
    }

    static func remainingSeconds(until fireAt: Date, now: Date = Date()) -> Int {
        max(1, Int(ceil(fireAt.timeIntervalSince(now))))
    }

    static func progress(from startedAt: Date, to fireAt: Date, now: Date = Date()) -> Double {
        let total = fireAt.timeIntervalSince(startedAt)
        guard total > 0.001 else { return 1 }
        return min(max(now.timeIntervalSince(startedAt) / total, 0), 1)
    }
}

/// Visual animation style when a prompt is added to the waiting queue.
enum QueueAnimationStyle: String, CaseIterable, Identifiable, Sendable {
    case ghostLift
    case peekAndTuck
    case shimmerCheck
    case ticketStub
    case none

    var id: String { rawValue }

    var label: String {
        switch self {
        case .ghostLift: "Ghost pill lift"
        case .peekAndTuck: "Brief peek & tuck"
        case .shimmerCheck: "Slot-in shimmer & checkmark"
        case .ticketStub: "Ticket stub slide-aside"
        case .none: "None"
        }
    }

    var summary: String {
        switch self {
        case .ghostLift: "A compact pill of your prompt lifts up out of the message box into the queue tray with a soft pulse."
        case .peekAndTuck: "When collapsed, the queue tray peeks open to show your new prompt joining the stack, then tucks back up."
        case .shimmerCheck: "Sweeps a luminous shimmer across the queue bar and briefly flashes a checkmark on the Queue button."
        case .ticketStub: "Folds your prompt sideways into a numbered #N ticket pill that snaps into the queue bar."
        case .none: "Adds directly to the queue with no extra animation."
        }
    }

    func flashText(for number: Int) -> String {
        switch self {
        case .ghostLift: "Queued \u{00B7} #\(number)"
        case .peekAndTuck: "Added #\(number)"
        case .shimmerCheck: "+1 Queued"
        case .ticketStub: "Ticket #\(number)"
        case .none: ""
        }
    }
}

enum QueueAnimationPreference {
    static let styleKey = "queueAnimationStyle"
    static let defaultStyle: QueueAnimationStyle = .ghostLift

    static var style: QueueAnimationStyle {
        AppPreferences.defaults.string(forKey: styleKey).flatMap(QueueAnimationStyle.init(rawValue:)) ?? defaultStyle
    }

    static func style(for rawValue: String) -> QueueAnimationStyle {
        QueueAnimationStyle(rawValue: rawValue) ?? defaultStyle
    }
}

/// One 1-tap favorite combo in the model picker's Quick Switch strip (provider + model + effort).
struct QuickModelFavorite: Codable, Identifiable, Equatable, Hashable, Sendable {
    /// "claude", "codex", or "gemini".
    var backend: String
    /// Model id or alias ("opus", "gpt-6.2-sol", "gemini-4-neon", or "" for Codex default).
    var model: String
    /// Effort level ("high", "medium", or "" for default).
    var effort: String
    /// Fallback display name when the live catalog hasn't loaded yet.
    var label: String

    var id: String { "\(backend)|\(model)|\(effort)" }
    var modelKey: String { "\(backend.lowercased())|\(model.lowercased())" }
}

/// Persistence and defaults for the model picker's Quick Switch favorites (up to 4 combos).
enum QuickModelFavorites {
    static let key = "quickModelFavorites"
    static let maxCount = 4

    static let defaults: [QuickModelFavorite] = [
        QuickModelFavorite(backend: "claude", model: "opus", effort: "high", label: "Opus 5.5"),
        QuickModelFavorite(backend: "codex", model: "gpt-6.2-sol", effort: "high", label: "GPT-6.2-Sol"),
        QuickModelFavorite(backend: "gemini", model: "gemini-4-neon", effort: "high", label: "Gemini 4 Neon"),
        QuickModelFavorite(backend: "claude", model: "sonnet", effort: "medium", label: "Sonnet 5.5"),
    ]

    static func load() -> [QuickModelFavorite] {
        guard let data = AppPreferences.defaults.data(forKey: key)
            ?? AppPreferences.defaults.string(forKey: key)?.data(using: .utf8),
              let decoded = try? JSONDecoder().decode([QuickModelFavorite].self, from: data)
        else {
            return defaults
        }
        return Array(decoded.prefix(maxCount))
    }

    static func save(_ items: [QuickModelFavorite]) {
        let clamped = Array(items.prefix(maxCount))
        if let data = try? JSONEncoder().encode(clamped) {
            AppPreferences.defaults.set(data, forKey: key)
        }
    }

    static func reset() -> [QuickModelFavorite] {
        AppPreferences.defaults.removeObject(forKey: key)
        return defaults
    }

    static func isPinned(backend: String, model: String, in items: [QuickModelFavorite]) -> Bool {
        let key = "\(backend.lowercased())|\(model.lowercased())"
        return items.contains { $0.modelKey == key }
    }

    /// Pins or unpins a model combo; capping at `maxCount` drops the oldest entry so the 2×2 grid stays tidy.
    static func toggle(_ item: QuickModelFavorite, in current: [QuickModelFavorite]) -> [QuickModelFavorite] {
        var next = current
        if let idx = next.firstIndex(where: { $0.modelKey == item.modelKey }) {
            next.remove(at: idx)
        } else {
            next.append(item)
            if next.count > maxCount {
                next.removeFirst(next.count - maxCount)
            }
        }
        save(next)
        return next
    }

    /// Updates an existing favorite's effort in place if pinned.
    static func updateEffort(_ effort: String, for backend: String, model: String, in current: [QuickModelFavorite]) -> [QuickModelFavorite] {
        let key = "\(backend.lowercased())|\(model.lowercased())"
        var next = current
        guard let idx = next.firstIndex(where: { $0.modelKey == key }) else { return current }
        next[idx].effort = effort
        save(next)
        return next
    }
}

/// Short scannable tier badges for model cards in the 2-column picker grid.
enum ModelTierBadge {
    static func badge(backend: String, id: String, name: String, isDefault: Bool = false, isRecommended: Bool = false) -> String? {
        if isDefault || id.isEmpty || id.lowercased() == "default" { return "Default" }
        let lower = "\(id) \(name)".lowercased()
        switch backend.lowercased() {
        case "claude":
            if lower.contains("opus") { return "Flagship" }
            if lower.contains("sonnet") { return "Daily" }
            if lower.contains("haiku") { return "Fast" }
            if lower.contains("fable") { return "Creative" }
        case "codex":
            if lower.contains("sol") { return "Flagship" }
            if lower.contains("astra") { return "Daily" }
            if lower.contains("luna") { return "Fast" }
            if lower.contains("terra") { return "Balanced" }
            if lower.contains("opus") { return "Proxy" }
            if lower.contains("sonnet") { return "Proxy" }
        case "gemini":
            if lower.contains("orchestrator") { return "Agentic" }
            if lower.contains("neon") { return "Flagship" }
            if lower.contains("carbon") { return "Daily" }
            if lower.contains("hydrogen") || lower.contains("flash") { return "Fast" }
        case "open":
            if isRecommended { return "Fastest" }
            return "Local"
        case "bedrock":
            if lower.contains("claude") || lower.contains("opus") || lower.contains("sonnet") || lower.contains("haiku") {
                return "Native"
            }
            return "AWS"
        default:
            break
        }
        return nil
    }

    static func shortEffort(_ effort: String) -> String {
        switch effort.lowercased() {
        case "": return "Default"
        case "minimal": return "Min"
        case "low": return "Low"
        case "medium": return "Med"
        case "high": return "High"
        case "xhigh": return "XHigh"
        case "max": return "Max"
        default: return effort.capitalized
        }
    }
}
