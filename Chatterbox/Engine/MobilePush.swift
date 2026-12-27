import CryptoKit
import Foundation
import Observation
import Security

struct PushCredentials: Codable, Sendable {
    var keyID: String
    var teamID: String
    var pem: String
    // The entry's access list names the two programs that read it (`readers`), by signing
    // identity, so it carries over updates. An older entry may name only the app, or anyone:
    // saving it again (Authorize Keychain Access) puts that right.
    static let service = Flavor.current.keychainPrefix + ".apns.app"
    static func read(allowInteraction: Bool = false) throws -> PushCredentials {
        // This item lives in the login keychain, so a quiet read needs the classic Keychain
        // switch too (KeychainQuietly); authentication UI options alone aren't enough.
        if allowInteraction { return try lookUp(allowInteraction: true) }
        guard let credentials = try KeychainQuietly.run({ try lookUp(allowInteraction: false) }) else {
            throw PushFailure.message("Couldn't safely access Keychain without prompting.")
        }
        return credentials
    }
    private static func lookUp(allowInteraction: Bool) throws -> PushCredentials {
        var value: CFTypeRef?
        var query: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service,
            kSecAttrAccount: "provider", kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne,
            kSecUseAuthenticationUI: allowInteraction ? kSecUseAuthenticationUIAllow : kSecUseAuthenticationUIFail]
        var status = SecItemCopyMatching(query as CFDictionary, &value)
        let migrating = status == errSecItemNotFound
        if migrating {
            query[kSecAttrService] = Flavor.current.keychainPrefix + ".apns"
            status = SecItemCopyMatching(query as CFDictionary, &value)
        }
        guard status == errSecSuccess, let data = value as? Data else {
            throw PushFailure.message(status == errSecItemNotFound ? "Import your APNs key first." : "Keychain access needs attention. In Settings → iPhone → Push notifications, click Authorize Keychain Access.")
        }
        let credentials = try JSONDecoder().decode(Self.self, from: data)
        if migrating { try credentials.save() }
        return credentials
    }
    func save() throws {
        _ = try P256.Signing.PrivateKey(pemRepresentation: pem)
        guard Self.validID(keyID), Self.validID(teamID) else { throw PushFailure.message("Key ID and Team ID must each be 10 letters or digits.") }
        let data = try JSONEncoder().encode(self)
        try Self.store(data, readers: Self.readers(executable: Bundle.main.executableURL))
        Task { await APNsProvider.shared.invalidateCache() }
    }
    /// Chatterbox's window and its background service, whichever of them is running. Empty
    /// outside an installed app (a test): then only the program that saves it can read it.
    static func readers(executable: URL?) -> [String] {
        guard let folder = executable?.deletingLastPathComponent() else { return [] }
        let app = folder.deletingLastPathComponent().deletingLastPathComponent()
        let daemon = folder.appendingPathComponent(Flavor.current.daemonName)
        guard app.pathExtension == "app", FileManager.default.isExecutableFile(atPath: daemon.path) else { return [] }
        return [app.path, daemon.path]
    }
    /// Replaces the entry instead of updating it: an update keeps the old access list, and macOS
    /// asks for a password to change one, but not to make a new entry with the right list.
    static func store(_ data: Data, readers: [String], in keychain: SecKeychain? = nil) throws {
        func failure(_ status: OSStatus) -> PushFailure { .message("Couldn’t store the APNs key in Keychain (\(status)).") }
        // Everything that can fail beforehand comes before the old entry goes.
        var programs: [SecTrustedApplication] = []
        for path in readers {
            var program: SecTrustedApplication?
            let status = SecTrustedApplicationCreateFromPath(path, &program)
            guard status == errSecSuccess, let program else { throw failure(status) }
            programs.append(program)
        }
        var access: SecAccess?
        // A nil list means just the program that's saving.
        let made = SecAccessCreate(service as CFString, programs.isEmpty ? nil : programs as CFArray, &access)
        guard made == errSecSuccess, let access else { throw failure(made) }
        let entry: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: "provider"]
        var find = entry, add = entry
        if let keychain { find[kSecMatchSearchList] = [keychain]; add[kSecUseKeychain] = keychain }
        add[kSecAttrAccess] = access
        var read = find, old: CFTypeRef?
        read[kSecReturnData] = true
        read[kSecUseAuthenticationUI] = kSecUseAuthenticationUIFail
        _ = KeychainQuietly.run { SecItemCopyMatching(read as CFDictionary, &old) }
        let removed = SecItemDelete(find as CFDictionary)
        guard removed == errSecSuccess || removed == errSecItemNotFound else { throw failure(removed) }
        add[kSecValueData] = data
        let status = SecItemAdd(add as CFDictionary, nil)
        guard status == errSecSuccess else {
            if let old = old as? Data { add[kSecValueData] = old; add[kSecAttrAccess] = nil; SecItemAdd(add as CFDictionary, nil) }
            throw failure(status)
        }
    }
    static func remove() {
        SecItemDelete([kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: "provider"] as CFDictionary)
        Task { await APNsProvider.shared.invalidateCache() }
    }
    static func validID(_ text: String) -> Bool {
        text.range(of: "^[A-Z0-9]{10}$", options: .regularExpression) != nil
    }
}

enum PushFailure: LocalizedError {
    case message(String)
    var errorDescription: String? { if case .message(let value) = self { return value }; return nil }
}

enum APNsJWT {
    static func base64(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
    static func make(_ credentials: PushCredentials, now: Date = Date()) throws -> String {
        let header = try JSONSerialization.data(withJSONObject: ["alg": "ES256", "kid": credentials.keyID])
        let body = try JSONSerialization.data(withJSONObject: ["iss": credentials.teamID, "iat": Int(now.timeIntervalSince1970)])
        let input = base64(header) + "." + base64(body)
        let key = try P256.Signing.PrivateKey(pemRepresentation: credentials.pem)
        return input + "." + base64(try key.signature(for: Data(input.utf8)).rawRepresentation)
    }
}

/// Serial, bounded delivery; URLSession negotiates HTTP/2 with Apple over TLS.
actor APNsProvider {
    static let shared = APNsProvider()
    private var cachedJWT: String?
    private var cachedAt = Date.distantPast
    private var cachedKey = ""
    static let topic = Flavor.current.mobileBundleID
    static func request(token: String, environment: String, jwt: String, payload: Data, collapse: String) -> URLRequest {
        let host = environment == "production" ? "api.push.apple.com" : "api.sandbox.push.apple.com"
        var request = URLRequest(url: URL(string: "https://\(host)/3/device/\(token)")!, timeoutInterval: 20)
        request.httpMethod = "POST"; request.httpBody = payload
        request.setValue("bearer \(jwt)", forHTTPHeaderField: "authorization")
        request.setValue(topic, forHTTPHeaderField: "apns-topic")
        request.setValue("alert", forHTTPHeaderField: "apns-push-type")
        request.setValue("10", forHTTPHeaderField: "apns-priority")
        request.setValue(String(Int(Date().addingTimeInterval(3600).timeIntervalSince1970)), forHTTPHeaderField: "apns-expiration")
        request.setValue(String(collapse.prefix(64)), forHTTPHeaderField: "apns-collapse-id")
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        return request
    }
    func invalidateCache() {
        cachedJWT = nil
        cachedAt = .distantPast
        cachedKey = ""
    }
    func send(token: String, environment: String, payload: Data, collapse: String) async throws -> Int {
        let jwt: String
        if let existing = cachedJWT, Date().timeIntervalSince(cachedAt) <= 3000 {
            jwt = existing
        } else {
            let credentials = try PushCredentials.read()
            // Include key contents only in a local hash, so replacing a key resets the cache.
            let fingerprint = APNsJWT.base64(Data(SHA256.hash(data: Data(credentials.pem.utf8)))) + credentials.keyID + credentials.teamID
            if cachedJWT == nil || cachedKey != fingerprint || Date().timeIntervalSince(cachedAt) > 3000 {
                cachedJWT = try APNsJWT.make(credentials); cachedAt = Date(); cachedKey = fingerprint
            }
            jwt = cachedJWT!
        }
        let request = Self.request(token: token, environment: environment, jwt: jwt, payload: payload, collapse: collapse)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw PushFailure.message("Apple returned an invalid response.") }
        if response.statusCode == 200 || response.statusCode == 410 { return response.statusCode }
        let reason = (try? JSONSerialization.jsonObject(with: data) as? [String: String])?["reason"] ?? "Unknown"
        throw PushFailure.message("Apple rejected the push (\(response.statusCode): \(reason)).")
    }
}

@MainActor @Observable final class MobilePush {
    static let shared = MobilePush()
    private(set) var status = "No pushes sent yet." {
        didSet {
            AppPreferences.defaults.set(status, forKey: "mobilePushLastStatus")
            RuntimeHooks.note("Mobile push: \(status)")
        }
    }
    var deliveryStatus: String {
        AppPreferences.defaults.string(forKey: "mobilePushLastStatus_chatterbox") ?? "No delivery recorded yet."
    }
    private func recordDelivery(_ message: String) {
        status = message
        AppPreferences.defaults.set(message, forKey: "mobilePushLastStatus_chatterbox")
    }
    /// Explicit user test through the same provider and topic as ordinary notifications.
    func testDelivery(_ deviceID: UUID, identity: String) async throws -> String {
        guard enabled else { throw PushFailure.message("Mobile notifications are disabled or the APNs key is not configured.") }
        guard let device = CompanionServer.shared.devices.first(where: { $0.id == deviceID }),
              let push = device.push, push.enabled else { throw PushFailure.message("Enable notifications in this device's app first.") }
        var event = Event(title: "Chatterbox test notification", body: "Your Mac sent this test through Chatterbox. Tap to open Chatterbox.", chat: nil, kind: "test")
        event.id = identity
        do {
            let defaults = AppPreferences.defaults
            let data = try Self.payload(event, previews: defaults.object(forKey: "mobilePushPreviews") as? Bool ?? true,
                                        sound: defaults.object(forKey: "mobilePushSound") as? Bool ?? true, host: push.host, label: push.label)
            let code = try await APNsProvider.shared.send(token: push.token, environment: push.environment, payload: data, collapse: identity)
            guard code == 200 else {
                CompanionServer.shared.clearPush(device.id, token: push.token)
                throw PushFailure.message("\(device.name) needs to register notifications again.")
            }
            let message = "Apple accepted the push to \(device.name) at \(Date().formatted(date: .omitted, time: .shortened))."
            recordDelivery(message)
            return message
        } catch {
            recordDelivery(error.localizedDescription)
            throw error
        }
    }
    private(set) var sending = false
    @ObservationIgnored private var queue: [Event] = []
    struct PushMedia: Sendable, Equatable {
        var id: UUID
        var name: String
        var revision: String?
        var maxPixels: Int?
        var isImage: Bool

        var dictionary: [String: Any] {
            var out: [String: Any] = ["id": id.uuidString, "name": name, "isImage": isImage]
            if let revision, !revision.isEmpty { out["rev"] = revision }
            if let maxPixels { out["max"] = maxPixels }
            return out
        }
    }

    struct Event {
        var title: String; var body: String; var chat: UUID?; var kind: String
        var id = UUID().uuidString
        var target: UUID? = nil
        var media: [PushMedia]? = nil
    }
    var configured: Bool { AppPreferences.defaults.bool(forKey: "mobilePushConfigured") }
    var enabled: Bool { configured && (AppPreferences.defaults.object(forKey: "mobilePushEnabled") as? Bool ?? true) && CompanionServer.shared.isEnabled }
    func configure(file: URL, keyID: String, teamID: String) throws {
        let pem = try String(contentsOf: file, encoding: .utf8)
        try PushCredentials(keyID: keyID.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
            teamID: teamID.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(), pem: pem).save()
        AppPreferences.defaults.set(true, forKey: "mobilePushConfigured")
        AppPreferences.defaults.set(keyID.uppercased(), forKey: "mobilePushKeyID")
        status = "Key saved. Enable notifications on each phone or iPad."
    }
    func removeKey() { PushCredentials.remove(); AppPreferences.defaults.set(false, forKey: "mobilePushConfigured"); status = "Key removed." }
    /// One alert per phone, even when it's paired twice: the pairing it used last.
    static func targets(_ devices: [CompanionServer.Device], for event: Event) -> [CompanionServer.Device] {
        var tokens = Set<String>()
        return devices.filter { $0.push?.enabled == true && (event.target == nil || $0.id == event.target) }
            .sorted { ($0.lastSeen ?? $0.pairedAt) > ($1.lastSeen ?? $1.pairedAt) }
            .filter { tokens.insert($0.push!.token).inserted }
    }
    /// An alert with the same id replaces the one before it on the phone. Each Mac counts its
    /// events from 1, so theirs are told apart by Mac; a usage limit is the account's, so every
    /// Mac's warning about it is the same one.
    static func collapseID(_ event: Event, host: String?) -> String {
        guard let host, event.kind != "usage" else { return event.id }
        return SHA256.hash(data: Data("\(host)|\(event.id)".utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }
    static func payload(_ event: Event, previews: Bool, sound: Bool, host: String? = nil, label: String? = nil) throws -> Data {
        let mediaItems = previews ? Array((event.media ?? []).prefix(4)) : []
        func build(bodyLimit: Int, mediaCount: Int) throws -> Data {
            var aps: [String: Any] = ["alert": ["title": previews ? String(event.title.prefix(120)) : "Chatterbox",
                "body": previews ? String(event.body.prefix(bodyLimit)) : "Open Chatterbox to see your update."],
                "thread-id": event.chat?.uuidString ?? "chatterbox"]
            if let label, !label.isEmpty, var alert = aps["alert"] as? [String: Any] {
                alert["subtitle"] = label
                aps["alert"] = alert
            }
            if sound { aps["sound"] = "default" }
            if mediaCount > 0 { aps["mutable-content"] = 1 }
            var body: [String: Any] = ["aps": aps, "kind": event.kind, "event": event.id]
            if let chat = event.chat { body["chat"] = chat.uuidString }
            if let host { body["host"] = host }
            if mediaCount > 0 { body["media"] = mediaItems.prefix(mediaCount).map(\.dictionary) }
            return try JSONSerialization.data(withJSONObject: body)
        }
        // Keep well below APNs's 4 KB payload cap even with rich media metadata attached.
        let full = try build(bodyLimit: 650, mediaCount: mediaItems.count)
        if full.count <= 3600 { return full }
        let trimmed = try build(bodyLimit: 240, mediaCount: mediaItems.count)
        if trimmed.count <= 3600 { return trimmed }
        return try build(bodyLimit: 240, mediaCount: min(mediaItems.count, 1))
    }
    func post(title: String, body: String, chat: UUID?, kind: String, identity: String? = nil, media: [PushMedia]? = nil) {
        guard enabled, AppPreferences.defaults.object(forKey: "mobilePush_\(kind)") as? Bool ?? true else { return }
        var event = Event(title: title, body: body, chat: chat, kind: kind, media: media)
        if let identity { event.id = identity }
        enqueue(event)
    }
    func test(_ device: UUID) {
        guard enabled else { status = "Import a key and turn on mobile notifications first."; return }
        enqueue(Event(title: "Chatterbox test notification", body: "This test was sent by Chatterbox on your Mac. Tap to open Chatterbox.", chat: nil, kind: "test", target: device))
    }
    #if DEBUG
    @ObservationIgnored private var ranSetup = false
    /// Local, explicitly requested setup and end-to-end checks through the real app identity.
    func runRequestedSetup() {
        guard !ranSetup else { return }
        ranSetup = true
        let args = CommandLine.arguments
        func argument(_ flag: String) -> String? {
            guard let i = args.firstIndex(of: flag), args.indices.contains(i + 1) else { return nil }
            return args[i + 1]
        }
        do {
            if let path = argument("--import-push-key") {
                let defaults = AppPreferences.defaults
                try configure(file: URL(fileURLWithPath: path), keyID: defaults.string(forKey: "mobilePushKeyID") ?? "",
                              teamID: defaults.string(forKey: "mobilePushTeamID") ?? "")
                _ = try PushCredentials.read()
                status = "App-owned Keychain entry verified without prompting."
            }
            if args.contains("--check-push-keychain") {
                _ = try PushCredentials.read()
                status = "App-owned Keychain entry verified without prompting."
            }
            if let value = argument("--test-push-device"), let id = UUID(uuidString: value) { test(id) }
        } catch { status = error.localizedDescription }
    }
    #endif
    /// Only a deliberate Settings action may bring up a system authorization dialog.
    func authorizeKeychain() {
        do {
            try PushCredentials.read(allowInteraction: true).save()
            status = "Keychain access verified."
        } catch { status = error.localizedDescription }
    }
    private func enqueue(_ event: Event) {
        guard queue.count < 100 else { status = "Too many updates waiting; a push was skipped."; return }
        queue.append(event)
        if !sending { sending = true; Task { await drain() } }
    }
    private func drain() async {
        defer { sending = false }
        while !queue.isEmpty {
            let event = queue.removeFirst()
            guard enabled else { continue }
            let defaults = AppPreferences.defaults
            let targets = Self.targets(CompanionServer.shared.devices, for: event)
            if targets.isEmpty { recordDelivery("No paired device has enabled notifications yet.") }
            for device in targets {
                guard let push = device.push else { continue }
                do {
                    let payload = try Self.payload(event, previews: defaults.object(forKey: "mobilePushPreviews") as? Bool ?? true,
                                                   sound: defaults.object(forKey: "mobilePushSound") as? Bool ?? true,
                                                   host: push.host, label: push.label)
                    let code = try await APNsProvider.shared.send(token: push.token, environment: push.environment, payload: payload,
                                                                  collapse: Self.collapseID(event, host: push.host))
                    let deviceTag = "\(device.name) (\(push.environment), \(device.id.uuidString.prefix(8)))"
                    if code == 410 {
                        CompanionServer.shared.clearPush(device.id, token: push.token)
                        recordDelivery("\(deviceTag) needs to register notifications again.")
                    } else {
                        recordDelivery("Apple accepted the push to \(deviceTag) for \u{201C}\(event.title)\u{201D} at \(Date().formatted(date: .omitted, time: .shortened)).")
                    }
                } catch { recordDelivery(error.localizedDescription) }
            }
        }
    }
}
