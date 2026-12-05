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
