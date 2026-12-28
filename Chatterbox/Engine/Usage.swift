import Foundation
import Observation

/// How full a conversation's context is, from the agent's own token counts.
struct ContextUsage: Equatable, Codable {
    /// Tokens the last request sent: the whole conversation so far, as the model saw it.
    var used: Int
    /// The model's context window, once the agent has reported it.
    var window: Int?

    var fraction: Double? {
        guard let window, window > 0 else { return nil }
        return min(1, Double(used) / Double(window))
    }
}

/// One usage-limit window, e.g. the 5-hour or 7-day allowance.
struct UsageWindow: Equatable, Identifiable, Codable {
    var id: String
    var label: String
    /// 0 to 1.
    var utilization: Double
    var resetsAt: Date?
    /// How fast it's being used lately, and when it would run out at that pace.
    var burn: UsageBurn?
}

/// The pace a limit is used at, from its recent readings.
struct UsageBurn: Equatable, Codable {
    /// Share of the limit per hour (0.12 = 12% an hour).
    var perHour: Double
    /// When it would be all used at this pace; nil while it isn't going up.
    var runsOutAt: Date?
    /// Runs out before the window resets.
    var beforeReset: Bool

    /// From readings (oldest first) over the last hour or so: the slope between the first
    /// and the last, once they're at least five minutes apart.
    static func from(_ readings: [(at: Date, used: Double)], now: Date, resetsAt: Date?) -> UsageBurn? {
        let recent = readings.filter { now.timeIntervalSince($0.at) <= 75 * 60 }
        guard let first = recent.first, let last = recent.last else { return nil }
        let span = last.at.timeIntervalSince(first.at)
        guard span >= 5 * 60 else { return nil }
        let perHour = max(0, (last.used - first.used) / span * 3600)
        let runsOut = perHour > 0.0001 ? last.at.addingTimeInterval((1 - last.used) / perHour * 3600) : nil
        return UsageBurn(perHour: perHour, runsOutAt: runsOut,
                         beforeReset: runsOut.map { run in resetsAt.map { run < $0 } ?? true } ?? false)
    }
}

/// A limit has fallen to 50%, 20% or 5% left: once each per window (per reset).
struct UsageWarning: Equatable {
    var backend: Backend
    var window: UsageWindow
    /// The share left that was crossed: 0.5, 0.2 or 0.05.
    var left: Double

    /// The same on every Mac signed in to the account, so a phone paired with two shows one.
    var pushIdentity: String {
        let period = window.resetsAt.map { String(Int(($0.timeIntervalSince1970 / 1800).rounded())) } ?? "none"
        return String("usage-\(backend.rawValue)-\(window.id)-\(Int((left * 100).rounded()))-\(period)".prefix(64))
    }

    var title: String { "\(backend.label): \(Int((left * 100).rounded()))% of your \(window.label) limit left" }
    var body: String {
        var parts: [String] = []
        if let burn = window.burn, burn.perHour > 0.0001 {
            parts.append("Using about \(Int((burn.perHour * 100).rounded()))% an hour.")
            if let run = burn.runsOutAt {
                parts.append("At this pace it runs out \(UsageWarning.time(run))" + (burn.beforeReset ? ", before it resets." : "."))
            }
        }
        if let reset = window.resetsAt { parts.append("Resets \(UsageWarning.time(reset)).") }
        return parts.joined(separator: " ")
    }

    static func time(_ date: Date) -> String {
        Calendar.current.isDateInToday(date) ? "at " + date.formatted(date: .omitted, time: .shortened)
            : date.formatted(.dateTime.weekday(.wide).hour().minute())
    }
}

/// Usage limits belong to the signed-in account, not one chat, so every chat on an agent
/// shows the same latest numbers.
@MainActor
@Observable
final class UsageLimits {
    static let shared = UsageLimits()

    private(set) var claude: [UsageWindow] = []
    private(set) var codex: [UsageWindow] = []
    private(set) var gemini: [UsageWindow] = []
    /// Active signed-in direct Claude account and plan (synced from the service on Mac).
    private(set) var claudeAccount: String?
    private(set) var claudePlan: String?

    /// Called when a limit falls to 50%, 20% or 5% left (the service posts it to the Mac and
    /// the phone). Once per level per window, kept across restarts.
    @ObservationIgnored var onWarning: (UsageWarning) -> Void = { _ in }
    /// Readings per backend and window, for the burn rate: the last two hours or so.
    @ObservationIgnored private var readings: [String: [(at: Date, used: Double)]] = [:]
    @ObservationIgnored var now: () -> Date = Date.init
    static let warningLevels: [Double] = [0.5, 0.2, 0.05]
    private static let warnedKey = "usageWarnedLevels"

    func windows(for backend: Backend) -> [UsageWindow] {
        switch backend {
        case .claude: claude
        case .codex: codex
        case .gemini: gemini
        }
    }

    /// Clears cached Claude limit windows when switching accounts so the previous account's
    /// numbers don't linger until the new account's first reply arrives.
    func clearClaude() {
        claude = []
        readings = readings.filter { !$0.key.hasPrefix("claude.") }
    }

    /// The Mac app with the background service: the service's numbers, as they are (the
    /// service keeps the readings and warns; the app only shows them).
    func show(claude: [UsageWindow], codex: [UsageWindow], gemini: [UsageWindow] = [],
              claudeAccount: String? = nil, claudePlan: String? = nil) {
        if claude != self.claude { self.claude = claude }
        if codex != self.codex { self.codex = codex }
        if gemini != self.gemini { self.gemini = gemini }
        if let claudeAccount, claudeAccount != self.claudeAccount { self.claudeAccount = claudeAccount }
        if let claudePlan, claudePlan != self.claudePlan { self.claudePlan = claudePlan }
    }

    /// `agy -p /usage --output-format json`: `command.data.groups`, each with `buckets` of a
    /// `window` ("5h", "weekly"), its `remaining_fraction` (0–1) and an ISO `reset_time`.
    /// Only the Gemini models' group: agy's Claude and GPT group isn't what Chatterbox's Gemini uses.
    func updateGemini(_ data: JSON?) {
        let groups = data?["groups"]?.array ?? []
        guard let group = groups.first(where: { ($0["name"]?.string ?? "").localizedCaseInsensitiveContains("gemini") }) ?? groups.first else { return }
        let iso = ISO8601DateFormatter()
        let order = ["5h", "weekly"]
        let fresh = (group["buckets"]?.array ?? []).compactMap { bucket -> UsageWindow? in
            guard let left = bucket["remaining_fraction"]?.double else { return nil }
            let window = bucket["window"]?.string ?? bucket["id"]?.string ?? "limit"
            let label = window == "5h" ? "5-hour" : window == "weekly" ? "Weekly" : (bucket["name"]?.string ?? window)
            return UsageWindow(id: window, label: label, utilization: max(0, min(1, 1 - left)),
                               resetsAt: bucket["reset_time"]?.string.flatMap { iso.date(from: $0) })
        }
        .sorted { (order.firstIndex(of: $0.id) ?? 99) < (order.firstIndex(of: $1.id) ?? 99) }
        guard !fresh.isEmpty else { return }
        gemini = fresh.map { track(.gemini, $0) }
    }

    /// Claude Code's `rate_limit_event`: `rate_limit_info.unifiedWindows` maps a window name
    /// (`five_hour`, `seven_day`, …) to a 0–1 `utilization` and a `resetsAt` in Unix seconds.
    func updateClaude(_ info: JSON?) {
        guard let windows = info?["unifiedWindows"]?.object, !windows.isEmpty else { return }
        let order = ["five_hour", "seven_day"]
        let fresh = windows.compactMap { key, value -> UsageWindow? in
            guard let used = value["utilization"]?.double else { return nil }
            return UsageWindow(id: key, label: Self.claudeLabel(key), utilization: used,
                               resetsAt: value["resetsAt"]?.double.map { Date(timeIntervalSince1970: $0) })
        }
        .sorted { (order.firstIndex(of: $0.id) ?? 99, $0.id) < (order.firstIndex(of: $1.id) ?? 99, $1.id) }
        claude = fresh.map { track(.claude, $0) }
    }

    /// Codex's rate-limit snapshot (`account/rateLimits/read` or the sparse
    /// `account/rateLimits/updated`): `primary` and `secondary` windows with `usedPercent`
    /// (0–100), `windowDurationMins`, and `resetsAt`. A missing window keeps its last value.
    func updateCodex(_ snapshot: JSON?) {
        guard let snapshot else { return }
        var merged = codex
        for key in ["primary", "secondary"] {
            guard let window = snapshot[key], let percent = window["usedPercent"]?.double else { continue }
            let minutes = window["windowDurationMins"]?.int
            let entry = UsageWindow(id: key, label: minutes.map(Self.durationLabel) ?? (key == "primary" ? "Primary" : "Secondary"),
                                    utilization: percent / 100,
                                    resetsAt: window["resetsAt"]?.double.map { Date(timeIntervalSince1970: $0) })
            if let index = merged.firstIndex(where: { $0.id == key }) { merged[index] = entry } else { merged.append(entry) }
        }
        codex = merged.sorted { $0.id < $1.id }.map { track(.codex, $0) }
    }

    /// Keeps the reading for the burn rate, adds the burn rate, and warns on a level crossed.
    private func track(_ backend: Backend, _ window: UsageWindow) -> UsageWindow {
        let key = backend.rawValue + "." + window.id
        let time = now()
        var list = readings[key] ?? []
        // A drop means the window reset: start over.
        if let last = list.last, window.utilization < last.used - 0.02 { list = [] }
        if list.last?.used != window.utilization || list.last.map({ time.timeIntervalSince($0.at) >= 60 }) ?? true {
            list.append((time, window.utilization))
        }
        list.removeAll { time.timeIntervalSince($0.at) > 2 * 3600 }
        readings[key] = list
        var result = window
        result.burn = UsageBurn.from(list, now: time, resetsAt: window.resetsAt)
        warnIfCrossed(backend, result, key: key)
        return result
    }

    private func warnIfCrossed(_ backend: Backend, _ window: UsageWindow, key: String) {
        let left = 1 - window.utilization
        // The lowest level reached; one warning, not one per level skipped past.
        guard let level = Self.warningLevels.last(where: { left <= $0 + 0.000_1 }) else { return }
        // Per window period: a new resetsAt starts the levels over.
        let period = window.resetsAt.map { String(Int($0.timeIntervalSince1970 / 60)) } ?? "none"
        let defaults = AppPreferences.defaults
        var warned = defaults.dictionary(forKey: Self.warnedKey) as? [String: String] ?? [:]
        let previous = warned[key].flatMap { entry -> (period: String, level: Double)? in
            let parts = entry.split(separator: "|")
            guard parts.count == 2, let level = Double(parts[1]) else { return nil }
            return (String(parts[0]), level)
        }
        if let previous, previous.period == period, previous.level <= level + 0.000_1 { return }
        warned[key] = "\(period)|\(level)"
        defaults.set(warned, forKey: Self.warnedKey)
        onWarning(UsageWarning(backend: backend, window: window, left: level))
    }

    private static func claudeLabel(_ key: String) -> String {
        switch key {
        case "five_hour": return "5-hour"
        case "seven_day": return "7-day"
        default: return key.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }

    private static func durationLabel(_ minutes: Int) -> String {
        if minutes % 1440 == 0 { return "\(minutes / 1440)-day" }
        if minutes % 60 == 0 { return "\(minutes / 60)-hour" }
        return "\(minutes)-minute"
    }
}

extension JSON {
    var double: Double? { if case .number(let n) = self { return n }; return nil }
}

/// Durable usage metadata. Telemetry errors never interrupt an agent turn.
enum TokenLedgerReporter {
    static func record(eventID: String, app: String, session: String, task: String?, provider: String,
                       model: String?, input: Int?, output: Int?, cached: Int?, written: Int?, reasoning: Int? = nil,
                       includesCache: Bool, cumulative: Bool = false) {
        guard input != nil || output != nil else { return }
        let env = ProcessInfo.processInfo.environment
        let root = env["TOKENLEDGER_EVENTS_DIR"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/TokenLedger/events")
        var event: [String: Any] = ["version": 1, "event_id": eventID, "app": app,
            "machine": ProcessInfo.processInfo.hostName, "session_id": session, "provider": provider,
            "timestamp": ISO8601DateFormatter().string(from: Date()), "source": "native",
            "input_includes_cache": includesCache, "counter_kind": cumulative ? "cumulative" : "request"]
        event["task_id"] = task; event["model"] = model
        event["input_tokens"] = input; event["output_tokens"] = output
        event["cached_input_tokens"] = cached; event["cache_write_tokens"] = written; event["reasoning_tokens"] = reasoning
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            // One file per process avoids cross-process append races; importer deduplicates replayed IDs.
            let file = root.appendingPathComponent("\(app)-\(ProcessInfo.processInfo.processIdentifier).jsonl")
            if !FileManager.default.fileExists(atPath: file.path) {
                guard FileManager.default.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { return }
            }
            let handle = try FileHandle(forWritingTo: file); defer { try? handle.close() }
            try handle.seekToEnd()
            var data = try JSONSerialization.data(withJSONObject: event); data.append(10)
            try handle.write(contentsOf: data)
        } catch { /* Collection must never affect chat execution. */ }
    }
}
