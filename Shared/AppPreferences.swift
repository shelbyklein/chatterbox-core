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

/// Optional delay before a submitted prompt actually leaves the device, so quick corrections can
/// be appended from the message box or recalled to edit.
enum SendDelayPreference {
    static let enabledKey = "sendDelayEnabled"
    static let secondsKey = "sendDelaySeconds"
    static let defaultSeconds = 5
    static let range = 1...30

    static var isEnabled: Bool { AppPreferences.defaults.bool(forKey: enabledKey) }
    static var seconds: Int {
        let raw = AppPreferences.defaults.object(forKey: secondsKey) as? Int ?? defaultSeconds
        return min(max(raw, range.lowerBound), range.upperBound)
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
}
