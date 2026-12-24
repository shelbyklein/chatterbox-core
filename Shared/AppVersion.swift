import Foundation

/// The version a running Chatterbox has, the same number on every device built from the same
/// code: the newest day in What's New and how many changes it lists ("2026.12.22.7" is the 7th
/// change of December 22). Every shipped change adds a line there, so the version moves by itself.
/// It's compiled in, so a window left open across an update still says the old one.
struct AppVersion: Hashable, Comparable, Sendable {
    /// "2026-12-22", as in Changelog.Day; empty for a build from before versions.
    let day: String
    let change: Int

    static let current = AppVersion(Changelog.days)
    /// A build that doesn't say: it's from before versions. Sent as "0".
    static let unversioned = AppVersion(day: "", change: 0)
    /// The request header a phone says its version in.
    static let header = "X-Chatterbox-Version"

    private init(day: String, change: Int) { self.day = day; self.change = change }

    init(_ days: [Changelog.Day]) {
        self.init(day: days.first?.id ?? "", change: days.first?.changes.count ?? 0)
    }

    init?(_ text: String?) {
        guard let text else { return nil }
        if text == "0" { self = .unversioned; return }
        let parts = text.split(separator: ".").map(String.init)
        guard parts.count == 4, parts.map(\.count).prefix(3) == [4, 2, 2],
              parts.allSatisfy({ $0.allSatisfy { ("0"..."9").contains($0) } }),
              let change = Int(parts[3]), change > 0, change < 10_000 else { return nil }
        self.init(day: parts[0...2].joined(separator: "-"), change: change)
    }

    var text: String { self == .unversioned ? "0" : day.replacingOccurrences(of: "-", with: ".") + ".\(change)" }

    static func < (a: Self, b: Self) -> Bool { (a.day, a.change) < (b.day, b.change) }

    /// What a device on this version hasn't got yet, newest first, as far as this build knows.
    func missing(from days: [Changelog.Day] = Changelog.days) -> [String] {
        guard self != .unversioned else { return [] }
        return days.prefix { $0.id >= day }.flatMap { $0.id == day ? Array($0.changes.dropLast(change)) : $0.changes }
    }
}

/// One of Shelby's devices in the Versions list.
struct DeviceVersion: Identifiable, Equatable {
    var id: String
    var name: String
    var icon: String
    /// nil until the device has said.
    var version: AppVersion?
    /// A Mac's open window, when it isn't on its service's version: installed, but not reopened.
    var window: AppVersion? = nil
    /// Out of reach now: the version is the last one it said.
    var offline = false

    enum State: Equatable { case current, behind, reopen, unknown }

    func state(newest: AppVersion) -> State {
        guard let version else { return .unknown }
        if version < newest { return .behind }
        if let window, window < version { return .reopen }
        return .current
    }

    static func newest(_ devices: [DeviceVersion]) -> AppVersion {
        devices.flatMap { [$0.version, $0.window] }.compactMap { $0 }.max() ?? .current
    }

    /// One line for all of them, and whether there's something to do.
    static func summary(_ devices: [DeviceVersion]) -> (text: String, state: State) {
        let newest = newest(devices)
        func names(_ state: State) -> [String] { devices.filter { $0.state(newest: newest) == state }.map(\.name) }
        let behind = names(.behind), reopen = names(.reopen), unknown = names(.unknown)
        if !behind.isEmpty {
            return ("\(behind.formatted(.list(type: .and))) \(behind.count == 1 ? "needs" : "need") an update", .behind)
        }
        if !reopen.isEmpty { return ("Reopen Chatterbox on \(reopen.formatted(.list(type: .and)))", .reopen) }
        if !unknown.isEmpty { return ("Haven’t heard from \(unknown.formatted(.list(type: .and))) yet", .unknown) }
        return (devices.count == 1 ? "On version \(newest.text)" : "All on the same version", .current)
    }
}
