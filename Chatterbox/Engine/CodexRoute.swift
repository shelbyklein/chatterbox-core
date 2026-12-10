import Foundation

/// How a Codex chat reaches OpenAI: always directly, through your ChatGPT sign-in
/// (`model_provider = openai`), with ChatGPT's hosted tools (image generation, apps such as
/// Gmail). EasyCLIProxy was removed (Shelby, 2026-12-09). The thread config names the provider
/// explicitly because ~/.codex/config.toml may still point Codex somewhere else (EasyCLIProxy's
/// own setup wrote `model_provider = "cpa-gui"` there). An open-weight model on the PC keeps
/// its own provider.
extension ChatSession {
    /// The thread config for this chat's connection, a key that changes when it does (which
    /// reopens the thread with the new connection), and what it is in words.
    var codexConnection: (config: [String: JSON], key: String, isDirect: Bool, summary: String) {
        if let model = record.openModel {
            return (openModelCodexConfig, "open:\(record.runOn ?? "mac"):\(model)", false,
                    "Open-weight model \(model) on \(RemoteMachine.pc.name). Hosted tools such as image generation aren't available.")
        }
        if let machine = runMachine {
            return (["model_provider": "openai"], "pc:direct", true, "Direct through \(machine.name)'s ChatGPT sign-in.")
        }
        let signedIn = Self.codexHasChatGPTSignIn
        return (["model_provider": "openai"], "direct", true,
                "Direct through your ChatGPT sign-in." + (signedIn ? "" : " Codex isn't signed in to ChatGPT: run `codex login`."))
    }

    /// A note for the agent when its connection changed since it was last told: a chat that
    /// used to go through EasyCLIProxy hears once that hosted tools are back.
    func takeCodexRouteUpdate() -> String? {
        guard record.codex != nil else { return nil }
        let connection = codexConnection
        let told = record.codex?.sentRoute
        guard told != connection.key else { return nil }
        record.codex?.sentRoute = connection.key
        record.codex?.route = nil
        guard let told, told.contains("proxy"), connection.isDirect else { return nil }
        return "<app_note>\nThis session now connects to Codex directly through the user's ChatGPT sign-in. ChatGPT's hosted tools, such as image generation, are available again: use them instead of asking for an API key.\n</app_note>"
    }

    /// Whether Codex is signed in to ChatGPT (not just a key), which the direct connection needs.
    nonisolated static var codexHasChatGPTSignIn: Bool {
        let file = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex/auth.json")
        guard let data = try? Data(contentsOf: file),
              let auth = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return (auth["auth_mode"] as? String)?.lowercased() == "chatgpt" || auth["tokens"] != nil
    }
}
