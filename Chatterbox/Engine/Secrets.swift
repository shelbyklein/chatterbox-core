import CryptoKit
import Foundation
import Observation
import Security

/// API keys, tokens, and account passwords for agents to use without seeing them.
///
/// Values live in the login Keychain (this device only); the names, notes, and scopes in
/// Application Support. A chat in scope gets each secret as an environment variable for the
/// commands its agent runs, and is told only the variable's name and what it's for. Any value
/// that turns up in a transcript is masked before it's shown or saved.
struct SecretEntry: Codable, Identifiable, Hashable {
    var id = UUID()
    /// What you call it ("Stripe test key").
    var name: String
    /// The environment variable ("STRIPE_TEST_KEY").
    var variable: String
    /// What it's for, told to agents ("Stripe test mode, for the PlayCase store").
    var note: String = ""
    /// For an account: the user name (not secret; agents get it as <VARIABLE>_USER).
    var username: String = ""
    /// All empty: every session. Otherwise, only sessions in these project folders,
    /// Studios (every session in the Studio), or Context Tags (e.g. "wordpress", "ios-app").
    /// Sidechats, sidequests and automation runs carry their parent's scope, so they get what it gets.
    var projects: [String] = []
    var studios: [UUID] = []
    var tags: [String] = []
    var hubs: [UUID] = []
    var created = Date()

    var isAccount: Bool { !username.isEmpty }
    var isEverywhere: Bool { projects.isEmpty && studios.isEmpty && tags.isEmpty && hubs.isEmpty }

    /// Letters, digits, and underscores, starting with a letter.
    static func variableName(from text: String) -> String {
        let cleaned = text.uppercased()
            .replacingOccurrences(of: "[^A-Z0-9]+", with: "_", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        return cleaned.first?.isLetter == true ? cleaned : (cleaned.isEmpty ? "" : "SECRET_" + cleaned)
    }

    static func isValidVariable(_ text: String) -> Bool {
        text.range(of: "^[A-Z][A-Z0-9_]*$", options: .regularExpression) != nil
    }
}

extension SecretEntry {
    /// Entries saved before Studios could be chosen have no `studios`.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        variable = try c.decode(String.self, forKey: .variable)
        note = try c.decodeIfPresent(String.self, forKey: .note) ?? ""
        username = try c.decodeIfPresent(String.self, forKey: .username) ?? ""
        projects = try c.decodeIfPresent([String].self, forKey: .projects) ?? []
        studios = try c.decodeIfPresent([UUID].self, forKey: .studios) ?? []
        tags = (try c.decodeIfPresent([String].self, forKey: .tags) ?? []).map(ContextTag.normalizeSlug).filter { !$0.isEmpty }
        hubs = try c.decodeIfPresent([UUID].self, forKey: .hubs) ?? []
        created = try c.decodeIfPresent(Date.self, forKey: .created) ?? Date()
    }
}

@MainActor
@Observable
final class SecretVault {
    static let shared = SecretVault()
    private nonisolated static let service = Flavor.current.keychainPrefix + ".secrets"

    private(set) var entries: [SecretEntry] = []
    /// Values, read from Keychain once; never shown in the app.
    @ObservationIgnored private var values: [UUID: String] = [:]
    /// Bumped on every change, so chats can tell their environment needs refreshing.
    private(set) var revision = 0

    private let directory: URL
    private var file: URL { directory.appendingPathComponent("Secrets.json") }
    private var fixtureDirectory: URL? { Self.usesFixtureStorage(directory) ? directory : nil }

    /// The service explicitly sets the *production* data directory. Only an isolated
    /// directory uses test files; setting the environment variable alone isn't test mode.
    static func usesFixtureStorage(_ directory: URL) -> Bool {
        let production = Flavor.current.dataDirectory
        return directory.resolvingSymlinksInPath().standardizedFileURL.path != production.resolvingSymlinksInPath().standardizedFileURL.path
    }

    init(directory: URL? = nil) {
        self.directory = directory ?? ProcessInfo.processInfo.environment["CHATTERBOX_DATA_DIR"]
            .flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
            ?? Flavor.current.dataDirectory
        try? reload()
    }

    /// Another process owns the Settings editor. Refresh without writing metadata or
    /// prompting, and discard removed values rather than leaving them in agent environments.
    func reload() throws {
        let saved: [SecretEntry]
        do { saved = try JSONDecoder().decode([SecretEntry].self, from: Data(contentsOf: file)) }
        catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError { saved = [] }
        let loaded = Dictionary(saved.compactMap { entry in
            Self.read(entry.id, fixtureDirectory: fixtureDirectory).map { (entry.id, $0) }
        }, uniquingKeysWith: { _, last in last })
        if entries != saved || values != loaded {
            entries = saved
            values = loaded
            revision += 1
        }
    }

    /// Called only after a user gesture in Settings, by the process that needs access.
    /// The native prompt runs off-main; its result stays in memory, never in an RPC reply.
    func authorize(_ id: UUID) async -> Bool {
        guard entries.contains(where: { $0.id == id }) else { return false }
        let fixture = fixtureDirectory
        let value = await Task.detached(priority: .userInitiated) {
            Self.read(id, fixtureDirectory: fixture, allowInteraction: true)
        }.value
        // The prompt may have been open while Settings removed or rescoped an entry.
        // Reconcile disk metadata before accepting its result; never resurrect a removal.
        do { try reload() } catch { return false }
        guard entries.contains(where: { $0.id == id }) else { return false }
        values[id] = value
        revision += 1
        return !(value ?? "").isEmpty
    }

    func hasValue(_ entry: SecretEntry) -> Bool { !(values[entry.id] ?? "").isEmpty }

    /// Compares a candidate password against the in-memory value for `id` without exposing the value.
    func matchesSavedValue(_ candidate: String, for id: UUID) -> Bool {
        guard let stored = values[id], !stored.isEmpty else { return false }
        return stored == candidate
    }

    /// Evaluates a captured Agent Browser login against saved secrets. Returns `nil` when an
    /// existing entry already stores the exact same password.
    func pendingBrowserLogin(
        for capture: BrowserCredentialHelper.StagedCapture,
        sitesFileURL: URL
    ) -> Companion.BrowserPendingLogin? {
        try? reload()
        let summaries = entries.map {
            BrowserCredentialHelper.SecretSummary(
                id: $0.id,
                name: $0.name,
                variable: $0.variable,
                username: $0.username,
                note: $0.note
            )
        }
        return BrowserCredentialHelper.buildPendingLogin(
            from: capture,
            entries: summaries,
            sitesFileURL: sitesFileURL
        ) { [weak self] id, password in
            self?.matchesSavedValue(password, for: id) ?? false
        }
    }

    /// A secret's value by its variable, for an MCP server's key (see ToolScopes).
    func value(forVariable variable: String) -> String? {
        entries.first { $0.variable == variable }.flatMap { values[$0.id] }.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Adds or updates an entry. A nil value keeps the one already stored.
    func save(_ entry: SecretEntry, value: String?) throws {
        if let value, !value.isEmpty {
            try Self.write(value, for: entry.id, fixtureDirectory: fixtureDirectory)
            values[entry.id] = value
        }
        if let index = entries.firstIndex(where: { $0.id == entry.id }) { entries[index] = entry } else { entries.append(entry) }
        persist()
    }

    func remove(_ entry: SecretEntry) {
        Self.delete(entry.id, fixtureDirectory: fixtureDirectory)
        values[entry.id] = nil
        entries.removeAll { $0.id == entry.id }
        persist()
    }

    private func persist() {
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(entries) { try? data.write(to: file, options: .atomic) }
        revision += 1
    }

    // MARK: - For chats

    func entries(for session: ChatSession) -> [SecretEntry] {
        inScope(of: session).filter(hasValue)
    }

    /// In the chat's scope but with no value this process can read: in the service, a key
    /// saved in Settings that chatterboxd hasn't been allowed to read from Keychain yet.
    func unavailable(for session: ChatSession) -> [SecretEntry] {
        inScope(of: session).filter { !hasValue($0) }
    }

    private func inScope(of session: ChatSession) -> [SecretEntry] {
        let folder = (session.record.sidechatProjectFolder ?? session.convertedProjectScope ?? session.record.worktreeOf ?? session.record.projectFolder).map(RuntimePaths.normalize)
        let studio = session.record.studioID
        let activeTags = Set(ContextTags.resolvedSlugs(for: session))
        let activeHubIDs = Set(Hubs.resolved(for: session).all.map(\.id))
        return entries.filter { entry in
            entry.isEverywhere
                || folder.map { f in entry.projects.contains { RuntimePaths.normalize($0) == f } } == true
                || studio.map(entry.studios.contains) == true
                || (!activeTags.isEmpty && entry.tags.contains { activeTags.contains(ContextTag.normalizeSlug($0)) })
                || (!activeHubIDs.isEmpty && entry.hubs.contains { activeHubIDs.contains($0) })
        }
    }

    /// The variables for a chat's commands.
    func environment(for session: ChatSession) -> [String: String] {
        var env: [String: String] = [:]
        for entry in entries(for: session) {
            env[entry.variable] = values[entry.id]
            if entry.isAccount { env[entry.variable + "_USER"] = entry.username }
        }
        return env
    }

    /// Changes whenever what a chat would get changes (values included, as a hash).
    func fingerprint(for session: ChatSession) -> String {
        let env = environment(for: session).sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "\n")
        return env.isEmpty ? "" : SHA256.hash(data: Data(env.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// What the agent is told: names and purposes, never values.
    func note(for session: ChatSession) -> String? {
        let available = entries(for: session), blocked = unavailable(for: session)
        guard !available.isEmpty || !blocked.isEmpty else { return nil }
        let lines = available.map { entry -> String in
            var line = "- $\(entry.variable)" + (entry.isAccount ? " (password) and $\(entry.variable)_USER (user name)" : "") + ": \(entry.name)"
            if !entry.note.isEmpty { line += " — " + entry.note }
            return line
        }
        var parts = ["<app_note>"]
        if !available.isEmpty {
            parts.append("""
            The user saved these for you to use. They're environment variables in every command you run; you don't see the values:
            \(lines.joined(separator: "\n"))
            Use them only by reference, as in curl -H "Authorization: Bearer $NAME". Never print, echo, log, or write a value into a file, a commit, a message, or a reply, and don't pass one to a site or service other than the one it's for. If one is missing or wrong, ask the user to update it in Chatterbox → Settings → Secrets.
            """)
        }
        if !blocked.isEmpty {
            let names = blocked.map { "$\($0.variable) (\($0.name))" }.joined(separator: ", ")
            parts.append("Also saved for this session, but Chatterbox's background service isn't allowed to read \(blocked.count == 1 ? "it" : "them") from Keychain yet, so \(blocked.count == 1 ? "it isn't" : "they aren't") in your environment: \(names). Ask the user to click Allow Background Access next to \(blocked.count == 1 ? "it" : "each") in Chatterbox → Settings → Secrets and choose Always Allow; you'll get \(blocked.count == 1 ? "it" : "them") with the next message.")
        }
        parts.append("</app_note>")
        return parts.joined(separator: "\n")
    }

    /// Masks any saved value in text (8 characters or longer, so short words aren't caught).
    /// Byte for byte, as the value was stored: a value leaks exactly as the agent's command got it.
    func redact(_ text: String) -> String {
        var result = text
        for entry in entries {
            guard let value = values[entry.id], value.count >= 8, Self.contains(result, value) else { continue }
            result = result.replacingOccurrences(of: value, with: "••••(\(entry.variable))", options: .literal)
        }
        return result
    }

    /// A byte search: Swift's own `contains` compares Characters and was most of each save's time.
    private static func contains(_ text: String, _ value: String) -> Bool {
        var text = text, value = value
        return text.withUTF8 { t in
            value.withUTF8 { v in t.count >= v.count && memmem(t.baseAddress, t.count, v.baseAddress, v.count) != nil }
        }
    }

    var hasRedactableValues: Bool { values.values.contains { $0.count >= 8 } }

    // MARK: - Keychain (a JSON file in the test data folder instead, under tests)

    private nonisolated static func testFile(_ id: UUID, directory: URL) -> URL {
        directory.appendingPathComponent("test-secret-\(id.uuidString)")
    }

    private nonisolated static func read(_ id: UUID, fixtureDirectory: URL?, allowInteraction: Bool = false) -> String? {
        if let fixtureDirectory { return try? String(contentsOf: testFile(id, directory: fixtureDirectory), encoding: .utf8) }
        var value: CFTypeRef?
        let query = [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: id.uuidString,
                     kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne,
                     kSecUseAuthenticationUI: allowInteraction ? kSecUseAuthenticationUIAllow : kSecUseAuthenticationUIFail] as CFDictionary
        // Opening Settings → Secrets refreshes the service's copy; that must never prompt.
        let status = allowInteraction ? SecItemCopyMatching(query, &value)
            : (KeychainQuietly.run { SecItemCopyMatching(query, &value) } ?? errSecInteractionNotAllowed)
        guard status == errSecSuccess, let data = value as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func write(_ value: String, for id: UUID, fixtureDirectory: URL?) throws {
        if let fixtureDirectory { try value.write(to: testFile(id, directory: fixtureDirectory), atomically: true, encoding: .utf8); return }
        let query = [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: id.uuidString] as CFDictionary
        let data = Data(value.utf8)
        let addAttributes = [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: id.uuidString,
                             kSecAttrLabel: "Chatterbox secret", kSecValueData: data,
                             kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly] as CFDictionary
        var status = KeychainQuietly.run { SecItemUpdate(query, [kSecValueData: data] as CFDictionary) } ?? errSecInteractionNotAllowed
        if status == errSecItemNotFound {
            status = SecItemAdd(addAttributes, nil)
        } else if status != errSecSuccess {
            // Updating an item owned by the other process (Mac app vs chatterboxd) can fail
            // non-interactively; replacing it cleanly hands ownership to the writer.
            SecItemDelete(query)
            status = SecItemAdd(addAttributes, nil)
        }
        guard status == errSecSuccess else {
            throw NSError(domain: "Chatterbox", code: Int(status), userInfo: [NSLocalizedDescriptionKey: "Couldn't save it in Keychain (\(status))."])
        }
    }

    private static func delete(_ id: UUID, fixtureDirectory: URL?) {
        if let fixtureDirectory { try? FileManager.default.removeItem(at: testFile(id, directory: fixtureDirectory)); return }
        SecItemDelete([kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: id.uuidString] as CFDictionary)
    }
}

/// Runs a Keychain read with prompts switched off. Login-keychain items show their access
/// dialog even with kSecUseAuthenticationUIFail; only the classic switch stops it. The switch
/// is process-wide, so every quiet read goes through this one lock. Nil if it can't be set.
enum KeychainQuietly {
    private static let lock = NSLock()
    static func run<T>(_ body: () throws -> T) rethrows -> T? {
        lock.lock()
        defer { lock.unlock() }
        var previous: DarwinBoolean = true
        guard SecKeychainGetUserInteractionAllowed(&previous) == errSecSuccess,
              SecKeychainSetUserInteractionAllowed(false) == errSecSuccess else { return nil }
        defer { SecKeychainSetUserInteractionAllowed(previous.boolValue) }
        return try body()
    }
}

extension ChatSession {
    /// Sent once whenever what this chat may use changes.
    func takeSecretsUpdate() -> String? {
        let vault = SecretVault.shared
        let key = (vault.entries(for: self).map { "\($0.variable):\($0.note):\($0.username)" }
                   + vault.unavailable(for: self).map { "?\($0.variable)" }).joined(separator: "|")
        guard key != (record.sentSecretsKey ?? "") else { return nil }
        record.sentSecretsKey = key
        return vault.note(for: self) ?? "<app_note>\nThe saved secrets you were told about earlier are no longer available.\n</app_note>"
    }

    /// Masks saved secret values in the transcript before it's shown or written to disk.
    /// This runs before every save, once a second while a reply streams, and a long chat has
    /// tens of thousands of rows: only rows new or changed since they were last masked with
    /// these same secrets are looked through. An unchanged row still shares its text with the
    /// copy kept here, so telling it apart costs nothing. A secret saved or changed in Settings
    /// changes the vault's revision, and every row is looked through again once.
    func redactSecrets() {
        let vault = SecretVault.shared
        guard vault.hasRedactableValues else { scrubbedRows = ScrubbedRows(); return }
        var cache = scrubbedRows
        scrubbedRows = ScrubbedRows()
        if cache.revision != vault.revision { cache = ScrubbedRows(revision: vault.revision) }
        var masked: [(index: Int, text: String, detail: String?)] = []
        do {
            let items = record.items
            for index in items.indices {
                let id = items[index].id, text = items[index].text, detail = items[index].detail
                if index < cache.rows.count, cache.rows[index].id == id, cache.rows[index].text == text, cache.rows[index].detail == detail { continue }
                let row = ScrubbedRow(id: id, text: vault.redact(text), detail: detail.map(vault.redact))
                if index < cache.rows.count { cache.rows[index] = row } else { cache.rows.append(row) }
                if row.text != text || row.detail != detail { masked.append((index, row.text, row.detail)) }
            }
            if cache.rows.count > items.count { cache.rows.removeLast(cache.rows.count - items.count) }
        }
        // Written once `items` is let go, so the transcript isn't copied for it.
        for row in masked {
            record.items[row.index].text = row.text
            record.items[row.index].detail = row.detail
        }
        scrubbedRows = cache
    }
}

/// A chat's rows as they were last masked, by position, with the vault revision they were masked with.
struct ScrubbedRows {
    var revision = -1
    var rows: [ScrubbedRow] = []
}

struct ScrubbedRow {
    var id: UUID
    var text: String
    var detail: String?
}
