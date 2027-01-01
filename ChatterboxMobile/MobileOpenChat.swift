import UIKit

/// The chat that was open when the app left the screen. iOS may close the app there, and the next
/// launch then goes back to it. Written only on the way to the background and used once, so a chat
/// that closes the app while it's on screen isn't opened again at every launch.
@MainActor
final class MobileOpenChat {
    struct Place: Codable, Equatable {
        /// The tab it was open in (ChatterboxTabs).
        var tab: String
        /// The Mac it's on (MobileStore.computerKey).
        var computer: String
        var chat: UUID
        /// The Hub and Space its list showed, for the way back.
        var hub: UUID?
        var space: String?
    }

    static let shared = MobileOpenChat()
    private static let key = "mobileOpenChat"
    private let defaults = AppPreferences.defaults
    private var open: Place?
    private var taken = false

    private init() {
        NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.save() }
        }
    }

    /// What's open in a tab; nil for only its list. A tab left behind closes its chat after the
    /// next one is on screen, so it only takes back its own.
    func note(_ place: Place?, in tab: String) {
        if let place { open = place } else if open?.tab == tab { open = nil }
    }

    /// At launch, once: what was open when the app last left the screen.
    func take() -> Place? {
        guard !taken else { return nil }
        taken = true
        let saved = defaults.data(forKey: Self.key)
        defaults.removeObject(forKey: Self.key)
        return saved.flatMap { try? JSONDecoder().decode(Place.self, from: $0) }
    }

    private func save() {
        // Gone again before the last place was looked at: it's still the one to go back to.
        guard taken else { return }
        if let open, let data = try? JSONEncoder().encode(open) { defaults.set(data, forKey: Self.key) }
        else { defaults.removeObject(forKey: Self.key) }
    }
}
