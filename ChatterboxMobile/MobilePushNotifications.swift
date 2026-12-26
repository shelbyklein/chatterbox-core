import Observation
import SwiftUI
import UIKit
import UserNotifications

@MainActor @Observable final class MobilePushNotifications: NSObject, UNUserNotificationCenterDelegate {
    static let shared = MobilePushNotifications()
    private(set) var status = "Notifications are off."
    var pendingChat: UUID?
    /// The Mac that sent the tapped alert (`MobileStore.computerKey`); nil from an older Mac.
    /// Set before `pendingChat`, which is what opens it.
    var pendingHost: String?
    var readingChat: UUID?
    /// The Mac `readingChat` is on: two Macs can each hold a copy of the same chat.
    var readingHost: String?
    /// Incremented whenever iOS delivers a device token so MobileStore syncs it immediately.
    private(set) var tokenRevision = 0
    var enabled: Bool { AppPreferences.defaults.bool(forKey: "pushEnabled") }
    /// What one paired Mac is told: this phone's Apple address, and what to call the Mac.
    func registration(for store: MobileStore) -> Companion.PushRegistration? {
        guard var registration else { return nil }
        registration.host = store.computerKey
        if let hosts = store.hosts, hosts.paired.count > 1 { registration.label = store.computerLabel }
        return registration
    }
    private var registration: Companion.PushRegistration? {
        guard let token = AppPreferences.defaults.string(forKey: "apnsToken") else { return nil }
        let environment = Bundle.main.object(forInfoDictionaryKey: "ChatterboxAPNsEnvironment") as? String
        return Companion.PushRegistration(token: token, environment: environment == "production" ? "production" : "sandbox", enabled: enabled)
    }
    func start() {
        UNUserNotificationCenter.current().delegate = self
        Task { await refreshPermission() }
        #if DEBUG
        let env = ProcessInfo.processInfo.environment
        if env["CHATTERBOX_TEST_HOST"] == "127.0.0.1", env["CHATTERBOX_TEST_PORT"] != String(Companion.port),
           let id = env["CHATTERBOX_TEST_PUSH_CHAT"].flatMap(UUID.init(uuidString:)) {
            pendingHost = env["CHATTERBOX_TEST_PUSH_HOST"]
            pendingChat = id
        }
        #endif
    }
    func enable() async {
        do {
            let granted = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
            AppPreferences.defaults.set(granted, forKey: "pushEnabled")
            if granted { status = "Connecting to Apple…"; UIApplication.shared.registerForRemoteNotifications() }
            else { status = "Allow notifications in iOS Settings → Chatterbox." }
        } catch { status = error.localizedDescription }
    }
    func disable() {
        AppPreferences.defaults.set(false, forKey: "pushEnabled")
        status = "Notifications are off."
    }
    func refreshPermission() async {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        if settings.authorizationStatus == .denied {
            disable(); status = "Notifications are disabled in iOS Settings."
        } else if enabled {
            UIApplication.shared.registerForRemoteNotifications()
        }
    }
    func receivedToken(_ data: Data) {
        AppPreferences.defaults.set(data.map { String(format: "%02x", $0) }.joined(), forKey: "apnsToken")
        tokenRevision += 1
        status = "Connecting to your Macs…"
    }
    func failed(_ error: Error) { status = "Apple registration failed: " + error.localizedDescription }
    func synced() { status = enabled ? "Notifications are on for this device." : "Notifications are off." }
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void) {
        let id = (response.notification.request.content.userInfo["chat"] as? String).flatMap(UUID.init(uuidString:))
        let host = response.notification.request.content.userInfo["host"] as? String
        Task { @MainActor in
            if let id { self.pendingHost = host; self.pendingChat = id }
            completionHandler()
        }
    }
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        let chat = (notification.request.content.userInfo["chat"] as? String).flatMap(UUID.init(uuidString:))
        let host = notification.request.content.userInfo["host"] as? String
        Task { @MainActor in
            // Only suppress the chat actively visible in front; other tabs, other chats, or
            // backgrounded transitions still get a banner and sound.
            let active = MobileAppState.shared.isActive
            let reading = chat != nil && chat == self.readingChat && (host == nil || host == self.readingHost)
            completionHandler(active && reading ? [] : [.banner, .sound])
        }
    }
}

final class MobilePushAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        MobilePushNotifications.shared.start()
        return true
    }
    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        MobilePushNotifications.shared.receivedToken(deviceToken)
    }
    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        MobilePushNotifications.shared.failed(error)
    }
}

struct MobileNotificationSettings: View {
    var body:some View {Form {MobileNotificationControls()}.navigationTitle("Notifications")}
}

struct MobileNotificationControls: View {
    @Environment(MobileStore.self) private var store
    private var push: MobilePushNotifications { .shared }
    private var macs: [MobileStore] { store.hosts?.paired ?? (store.isPaired ? [store] : []) }
    var body: some View {
        Section {
            Toggle("Notifications", isOn: Binding(get: { push.enabled }, set: { on in
                Task {
                    if on { await push.enable() } else { push.disable() }
                    await syncAll()
                }
            }))
            .disabled(macs.isEmpty)
            Text(push.status).font(.callout).foregroundStyle(.secondary)
            Button("Open iOS Settings") {
                UIApplication.shared.open(URL(string: UIApplication.openSettingsURLString)!)
            }
            Button("Reconnect Notifications") {
                Task { await push.refreshPermission(); await syncAll() }
            }
            .disabled(macs.isEmpty)
        } header: { Text("Notifications") } footer: {
            Text("Each Mac sends alerts for its own chats while it’s awake. Tap an alert to open its chat.")
        }
        // A Mac's push key can be added at any time: ask again each time this page opens.
        .task { await syncAll() }
        if push.enabled, !macs.isEmpty {
            Section {
                ForEach(macs, id: \.computerKey) { mac in
                    let state = mac.pushState
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Image(systemName: state.icon).foregroundStyle(state.color).frame(width: 22)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(mac.computerLabel)
                            Text(state.text).font(.callout).foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("push-mac-\(mac.defaultComputerLabel)")
                }
            } header: { Text("Alerts from") } footer: {
                if macs.count > 1, let name = store.hosts?.primary?.computerLabel { Text("Widgets use \(name).") }
            }
        }
    }

    private func syncAll() async {
        await withTaskGroup(of: Void.self) { group in
            for mac in macs { group.addTask { @MainActor in await mac.syncPushRegistration(force: true) } }
        }
    }
}

/// Whether one paired Mac sends this phone alerts.
enum MobilePushState: Equatable {
    case waiting, connected, noKey, failed(String)

    var text: String {
        switch self {
        case .waiting: "Connecting…"
        case .connected: "Sends alerts"
        case .noKey: "Not set up to send. On that Mac, open Settings → iPhone → Push notifications."
        case .failed(let why): why
        }
    }
    var icon: String {
        switch self {
        case .waiting: "ellipsis.circle"
        case .connected: "checkmark.circle.fill"
        case .noKey, .failed: "exclamationmark.triangle.fill"
        }
    }
    var color: Color {
        switch self {
        case .waiting: .secondary
        case .connected: .green
        case .noKey, .failed: .orange
        }
    }
}
