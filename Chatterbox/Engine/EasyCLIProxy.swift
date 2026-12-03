import Foundation
import Observation

/// EasyCLIProxyAPI (CLIProxyAPI with a Mac app): a local server that pools your Claude and
/// ChatGPT sign-ins and balances requests across them. Chatterbox can send Claude chats,
/// Codex chats, or both through it (Settings). It reads the proxy's own config for the
/// address and access key, so nothing is copied or stored here, and falls back to the
/// direct connection whenever the proxy isn't answering.
@MainActor
@Observable
final class EasyCLIProxy {
    static let shared = EasyCLIProxy()
    static let enabledKey = "easyCLIProxyEnabled"
    static let claudeKey = "proxyClaudeChats"
    static let codexKey = "proxyCodexChats"

    struct Endpoint: Equatable {
        var host: String
        var port: Int
        var key: String
        var base: String { "http://\(host):\(port)" }

        /// The same proxy, as an agent on the PC reaches it: a tunneled port there.
        func onPC(port: Int) -> Endpoint { Endpoint(host: "127.0.0.1", port: port, key: key) }
        /// The tunnel that makes `onPC(port:)` lead here.
        func forward(fromPC port: Int) -> RemoteLaunch.Forward { .init(remotePort: port, host: host, port: self.port) }
    }

    /// PC ports for the tunnel back to the proxy: one for the PC's shared Codex server, and a
    /// range for Claude agents, one each (by chat id), so one ending doesn't cut off another.
    static let pcCodexPort = Flavor.current.pcCodexPort
    static func pcClaudePort(for id: UUID) -> Int { Flavor.current.pcClaudeBasePort + (Int(id.uuid.0) << 8 | Int(id.uuid.1)) % 500 }

    /// The proxy if it's answering, whether or not it's on for this agent in Settings (a
    /// session that picked EasyCLIProxy as its connection). Nil when EasyCLIProxy integration is off.
    func available() -> Endpoint? {
        guard isEnabled else { return nil }
        refreshIfStale()
        return isRunning ? endpoint : nil
    }

    private(set) var endpoint: Endpoint?
    private(set) var isRunning = false
    private(set) var modelCount = 0
    @ObservationIgnored private var checked = Date.distantPast

    /// Master switch for EasyCLIProxy integration. When unset, follows whether either per-agent
    /// proxy toggle is already on (so existing setups keep working and direct-only setups stay clean).
    var isEnabled: Bool {
        if let explicit = AppPreferences.defaults.object(forKey: Self.enabledKey) as? Bool { return explicit }
        return AppPreferences.defaults.bool(forKey: Self.claudeKey) || AppPreferences.defaults.bool(forKey: Self.codexKey)
    }

    var claudeOn: Bool { isEnabled && AppPreferences.defaults.bool(forKey: Self.claudeKey) }
    var codexOn: Bool { isEnabled && AppPreferences.defaults.bool(forKey: Self.codexKey) }

    /// The proxy to use for this agent right now, if it's turned on and answering.
    func active(for backend: Backend) -> Endpoint? {
        guard isEnabled else { return nil }
        refreshIfStale()
        guard isRunning, let endpoint, backend != .gemini, backend == .claude ? claudeOn : codexOn else { return nil }
        return endpoint
    }

    /// The app's config, then a standalone install's.
    static var configFiles: [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return [home.appendingPathComponent("Library/Application Support/com.cpa.gui/cpa-core/config.yaml"),
                home.appendingPathComponent("cliproxyapi/config.yaml")]
    }

    /// host, port, and the first access key, from the proxy's YAML.
    static func readEndpoint() -> Endpoint? {
        for file in configFiles {
            guard let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
            var host = "127.0.0.1", port = 8317, key: String?
            var section = "", inServer = false, inKeys = false
            for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
                let line = String(raw)
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("#") || trimmed.isEmpty { continue }
                let indent = line.prefix { $0 == " " }.count
                func value(_ prefix: String) -> String? {
                    guard trimmed.hasPrefix(prefix) else { return nil }
                    var v = String(trimmed.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                    if let hash = v.range(of: " #") { v = String(v[..<hash.lowerBound]) }
                    return v.trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
                }
                if indent == 0 { section = trimmed; inServer = trimmed == "server:"; inKeys = false; continue }
                if inServer, indent == 2 {
                    if let v = value("host:"), !v.isEmpty { host = v == "0.0.0.0" ? "127.0.0.1" : v }
                    if let v = value("port:"), let p = Int(v) { port = p }
                }
                if section == "access:" {
                    if trimmed == "api-keys:" { inKeys = true; continue }
                    if inKeys, trimmed.hasPrefix("- "), key == nil, let v = value("- "), !v.isEmpty { key = v }
                }
            }
            if let key { return Endpoint(host: host, port: port, key: key) }
        }
        return nil
    }

    func refreshIfStale() {
        guard Date().timeIntervalSince(checked) > 15 else { return }
        checked = Date()
        Task { await refresh() }
    }

    /// Reads the config and asks the proxy for its models. Skipped while the integration is off.
    func refresh() async {
        checked = Date()
        guard isEnabled else { isRunning = false; modelCount = 0; return }
        let found = Self.readEndpoint()
        endpoint = found
        guard let found, let url = URL(string: found.base + "/v1/models") else { isRunning = false; modelCount = 0; return }
        var request = URLRequest(url: url)
        request.timeoutInterval = 2
        request.setValue("Bearer " + found.key, forHTTPHeaderField: "Authorization")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            isRunning = false; modelCount = 0; return
        }
        isRunning = true
        modelCount = (object["data"] as? [Any])?.count ?? 0
    }

    /// Codex thread config that routes it through the proxy (the token travels in the
    /// request to Codex, not in any process's environment).
    func codexConfig(_ endpoint: Endpoint) -> [String: JSON] {
        ["model_providers.easycliproxy": ["name": "EasyCLIProxyAPI", "base_url": .string(endpoint.base + "/v1"),
                                          "experimental_bearer_token": .string(endpoint.key), "wire_api": "responses"],
         "model_provider": "easycliproxy"]
    }

    /// Whether Codex is signed in to ChatGPT (not just a key), which the direct connection
    /// needs.
    static var codexHasChatGPTSignIn: Bool {
        let file = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex/auth.json")
        guard let data = try? Data(contentsOf: file),
              let auth = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return (auth["auth_mode"] as? String)?.lowercased() == "chatgpt" || auth["tokens"] != nil
    }

    /// The provider Codex uses without the proxy: the user's own choice, or OpenAI.
    static var directCodexProvider: String {
        let file = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex/config.toml")
        for line in ((try? String(contentsOf: file, encoding: .utf8)) ?? "").split(separator: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("[") { break }   // Only top-level keys.
            if t.hasPrefix("model_provider"), let eq = t.firstIndex(of: "=") {
                return t[t.index(after: eq)...].trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
            }
        }
        return "openai"
    }
}
