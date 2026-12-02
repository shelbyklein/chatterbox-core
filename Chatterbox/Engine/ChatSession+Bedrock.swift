import Foundation

/// Amazon Bedrock models on this Mac: Claude models run natively through Claude Code's
/// Bedrock mode (`CLAUDE_CODE_USE_BEDROCK=1`), and non-Claude Bedrock models (Amazon Nova,
/// Ergo, Meta Llama, DeepSeek, GPT, Grok, Kimi, Mistral, etc.) run through Claude Code
/// pointed at `BedrockBridge`, our local SigV4 ConverseStream bridge.
extension ChatSession {
    /// Picks an Amazon Bedrock model (nil returns to the agent's normal models).
    func setBedrockModel(_ model: String?) {
        if let remoteCommand { remoteCommand("settings", ["bedrockModel": model.map(JSON.string) ?? .null]); return }
        guard model != record.bedrockModel else { return }
        if let model {
            record.openModel = nil
            if record.backend != .claude {
                setBackend(.claude)
                guard record.backend == .claude else { return }
            }
            record.bedrockModel = model
            restartClaudeForNewTools()
        } else {
            record.bedrockModel = nil
            if record.backend == .claude { restartClaudeForNewTools() }
        }
        noteSettingsChange()
        onChange?(self)
    }

    /// True when this chat is running a non-Claude model on Amazon Bedrock through the local bridge.
    var usesBedrockBridge: Bool {
        guard let model = record.bedrockModel else { return false }
        return !BedrockModels.isClaudeModel(model)
    }

    /// Starts the local Bedrock ConverseStream bridge before launching Claude Code for a non-Claude Bedrock model.
    func prepareBedrockModel() async throws {
        guard usesBedrockBridge else { return }
        _ = try await BedrockBridge.shared.ensureStarted()
    }

    /// Environment variables for launching Claude Code against Amazon Bedrock.
    var bedrockClaudeEnvironment: [String: String] {
        guard let model = record.bedrockModel else { return [:] }
        if BedrockModels.isClaudeModel(model) {
            return [
                "CLAUDE_CODE_USE_BEDROCK": "1",
                "AWS_REGION": BedrockModels.region,
                "AWS_PROFILE": BedrockModels.profile,
                "ANTHROPIC_SMALL_FAST_MODEL": BedrockModels.shared.smallClaudeModelID,
                "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1",
            ]
        }
        guard let base = BedrockBridge.shared.baseURL else { return [:] }
        return [
            "ANTHROPIC_BASE_URL": base,
            "ANTHROPIC_AUTH_TOKEN": BedrockBridge.shared.token,
            "ANTHROPIC_API_KEY": "",
            "ANTHROPIC_DEFAULT_OPUS_MODEL": model,
            "ANTHROPIC_DEFAULT_SONNET_MODEL": model,
            "ANTHROPIC_DEFAULT_HAIKU_MODEL": model,
            "ANTHROPIC_SMALL_FAST_MODEL": model,
            "CLAUDE_CODE_SUBAGENT_MODEL": model,
            "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1",
        ]
    }
}
