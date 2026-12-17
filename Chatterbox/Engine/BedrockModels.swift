import CryptoKit
import Foundation
import Network
import Observation

/// A text/chat model available through Amazon Bedrock (cross-region inference profile or foundation model).
struct BedrockModel: Identifiable, Codable, Equatable, Sendable {
    var id: String
    var name: String
    var provider: String
    var isClaude: Bool
    var recommended: Bool
    var supportsImages: Bool = true
}

/// Discovers and tracks Amazon Bedrock models for the user's configured AWS CLI profile and region.
@MainActor
@Observable
final class BedrockModels {
    static let shared = BedrockModels()

    nonisolated static let enabledKey = "bedrockEnabled"
    nonisolated static let profileKey = "bedrockProfile"
    nonisolated static let regionKey = "bedrockRegion"
    nonisolated static let defaultProfile = "bedrock"
    nonisolated static let defaultRegion = "us-east-2"

    /// Default small/fast Claude Bedrock model for Claude Code helper calls (titles, etc.).
    nonisolated static let defaultSmallClaudeModel = "us.anthropic.claude-haiku-4-5-20251001-v1:0"

    private(set) var models: [BedrockModel] = BedrockModels.fallbackModels
    private(set) var refreshing = false
    private(set) var lastError: String?
    private(set) var loadedLive = false
    private var checkedAt: Date?

    nonisolated static var profile: String {
        let saved = AppPreferences.defaults.string(forKey: profileKey)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return saved.isEmpty ? defaultProfile : saved
    }

    nonisolated static var region: String {
        let saved = AppPreferences.defaults.string(forKey: regionKey)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !saved.isEmpty { return saved }
        if let fromConfig = regionInAWSConfig(profile: profile), !fromConfig.isEmpty { return fromConfig }
        return defaultRegion
    }

    /// Enabled by default whenever `~/.aws/config` has the configured profile, or turned on explicitly in Settings.
    nonisolated static var enabled: Bool {
        if let explicit = AppPreferences.defaults.object(forKey: enabledKey) as? Bool { return explicit }
        return hasAWSProfile(profile)
    }

    nonisolated static func locateAWSBinary() -> String? {
        BinaryLocator.find("aws", customPathKey: "awsPath")
    }

    nonisolated static func isClaudeModel(_ id: String) -> Bool {
        let lower = id.lowercased()
        return lower.contains(".anthropic.claude-") || lower.hasPrefix("anthropic.claude-")
    }

    /// Reads `~/.aws/config` to check whether `[profile <name>]` (or `[default]`) exists.
    nonisolated static func hasAWSProfile(_ name: String) -> Bool {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".aws/config")
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return false }
        let wanted = name == "default" ? "[default]" : "[profile \(name)]"
        return text.split(whereSeparator: \.isNewline).contains {
            $0.trimmingCharacters(in: .whitespaces) == wanted
        }
    }

    /// Reads the `region = ...` line for `profile` from `~/.aws/config`, if present.
    nonisolated static func regionInAWSConfig(profile name: String) -> String? {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".aws/config")
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let wanted = name == "default" ? "[default]" : "[profile \(name)]"
        var inSection = false
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") || line.hasPrefix(";") { continue }
            if line.hasPrefix("[") { inSection = (line == wanted); continue }
            guard inSection, let eq = line.firstIndex(of: "=") else { continue }
            let key = line[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
            if key == "region" {
                let value = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
                return value.isEmpty ? nil : value
            }
        }
        return nil
    }

    /// Small/fast Claude model ID for `ANTHROPIC_SMALL_FAST_MODEL` when running Claude Code on Bedrock.
    var smallClaudeModelID: String {
        if models.contains(where: { $0.id == Self.defaultSmallClaudeModel }) { return Self.defaultSmallClaudeModel }
        if let haiku = models.first(where: { $0.isClaude && $0.id.contains("haiku-4-5") }) { return haiku.id }
        if let haiku = models.first(where: { $0.isClaude && $0.id.contains("haiku") && !$0.id.contains("5-5") }) { return haiku.id }
        return Self.defaultSmallClaudeModel
    }

    func displayName(for id: String) -> String {
        if let found = models.first(where: { $0.id == id }) { return found.name }
        return Self.cleanName(fromID: id, rawName: nil).name
    }

    func providerName(for id: String) -> String {
        if let found = models.first(where: { $0.id == id }) { return found.provider }
        return Self.cleanName(fromID: id, rawName: nil).provider
    }

    func refresh(force: Bool = false) async {
        guard Self.enabled else { return }
        if !force, let checkedAt, Date().timeIntervalSince(checkedAt) < 300, loadedLive { return }
        guard !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        checkedAt = Date()
        let profile = Self.profile
        let region = Self.region
        guard let aws = Self.locateAWSBinary() else {
            lastError = "AWS CLI (`aws`) not found."
            return
        }
        do {
            async let profilesData = Self.runAWS(aws, arguments: [
                "bedrock", "list-inference-profiles",
                "--region", region, "--profile", profile,
                "--output", "json"
            ])
            async let foundationData = try? Self.runAWS(aws, arguments: [
                "bedrock", "list-foundation-models",
                "--region", region, "--profile", profile,
                "--output", "json"
            ])
            let (profiles, foundations) = (try await profilesData, await foundationData)
            let parsed = Self.parseCatalog(inferenceProfiles: profiles, foundationModels: foundations)
            if !parsed.isEmpty {
                models = parsed
                Self.updateImageSupportCache(parsed)
                loadedLive = true
                lastError = nil
            } else {
                lastError = "No active Bedrock text models found in \(region)."
            }
        } catch {
            lastError = error.localizedDescription
        }
    }

    // Thread-safe lookup of image modality support for BedrockBridge.
    private nonisolated static let imageSupportLock = NSLock()
    private nonisolated(unsafe) static var imageSupportByID: [String: Bool] = Dictionary(
        uniqueKeysWithValues: fallbackModels.map { ($0.id, $0.supportsImages) }
    )

    nonisolated static func updateImageSupportCache(_ models: [BedrockModel]) {
        imageSupportLock.withLock {
            for m in models { imageSupportByID[m.id] = m.supportsImages }
        }
    }

    nonisolated static func supportsImages(for modelID: String) -> Bool {
        if let known = imageSupportLock.withLock({ imageSupportByID[modelID] }) { return known }
        let lower = modelID.lowercased()
        // Known text-only Bedrock model families when catalog hasn't refreshed yet.
        if ["ergo-", "nova-micro", "deepseek.", "qwen3-coder", "qwen3-235b", "qwen3-32b", "qwen3-next", "minimax.", "devstral", "gpt-oss", "glm-"].contains(where: { lower.contains($0) }) {
            return false
        }
        return true
    }

    // MARK: - Catalog parsing & curation

    nonisolated static let fallbackModels: [BedrockModel] = [
        BedrockModel(id: "us.anthropic.claude-sonnet-4-6", name: "Claude Sonnet 4.6", provider: "Anthropic", isClaude: true, recommended: true, supportsImages: true),
        BedrockModel(id: "us.anthropic.claude-opus-4-6-v1", name: "Claude Opus 4.6", provider: "Anthropic", isClaude: true, recommended: true, supportsImages: true),
        BedrockModel(id: "us.anthropic.claude-haiku-4-5-20251001-v1:0", name: "Claude Haiku 4.5", provider: "Anthropic", isClaude: true, recommended: true, supportsImages: true),
        BedrockModel(id: "us.amazon.ergo-1.0", name: "Amazon Ergo 1.0", provider: "Amazon", isClaude: false, recommended: true, supportsImages: false),
        BedrockModel(id: "us.amazon.nova-2-lite-v1:0", name: "Nova 2 Lite", provider: "Amazon", isClaude: false, recommended: true, supportsImages: true),
        BedrockModel(id: "us.amazon.nova-pro-v1:0", name: "Nova Pro", provider: "Amazon", isClaude: false, recommended: true, supportsImages: true),
        BedrockModel(id: "deepseek.v3.2", name: "DeepSeek V3.2", provider: "DeepSeek", isClaude: false, recommended: true, supportsImages: false),
        BedrockModel(id: "qwen.qwen3-coder-480b-a35b-v1:0", name: "Qwen3 Coder 480B", provider: "Qwen", isClaude: false, recommended: true, supportsImages: false),
        BedrockModel(id: "moonshotai.kimi-k2.5", name: "Kimi K2.5", provider: "Moonshot", isClaude: false, recommended: true, supportsImages: true),
        BedrockModel(id: "mistral.mistral-large-3-675b-instruct", name: "Mistral Large 3", provider: "Mistral", isClaude: false, recommended: true, supportsImages: true),
    ]

    private nonisolated static let excludedFragments = [
        ".stability.", ".embed", "embed-", ".pegasus", ".rerank", "voxtral", "safeguard",
        "nova-canvas", "nova-reel", "nova-sonic", "titan-embed", "titan-image", "marengo",
        "nova-premier", "claude-3-haiku", "deepseek.r1", "llama4-maverick", "llama4-scout",
        "llama3-1-", "llama3-2-", "llama3-3-", "palmyra-x4", "palmyra-x5",
    ]

    private nonisolated static let recommendedIDs: [String] = [
        "us.anthropic.claude-sonnet-4-6",
        "us.anthropic.claude-opus-4-6-v1",
        "us.anthropic.claude-haiku-4-5-20251001-v1:0",
        "us.amazon.ergo-1.0",
        "us.amazon.nova-2-lite-v1:0",
        "us.amazon.nova-pro-v1:0",
        "deepseek.v3.2",
        "qwen.qwen3-coder-480b-a35b-v1:0",
        "moonshotai.kimi-k2.5",
        "us.moonshotai.kimi-k3.1",
        "mistral.mistral-large-3-675b-instruct",
        "minimax.minimax-m2.5",
    ]

    private struct FoundationInfo {
        var id: String
        var name: String
        var isActive: Bool
        var supportsText: Bool
        var supportsImages: Bool
        var onDemand: Bool
    }

    private nonisolated static func parseFoundationModels(_ data: Data?) -> [String: FoundationInfo] {
        guard let data,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = root["modelSummaries"] as? [[String: Any]] else { return [:] }
        var map: [String: FoundationInfo] = [:]
        for entry in list {
            guard let id = entry["modelId"] as? String else { continue }
            let lifecycle = (entry["modelLifecycle"] as? [String: Any])?["status"] as? String ?? "ACTIVE"
            let inputs = (entry["inputModalities"] as? [String]) ?? []
            let outputs = (entry["outputModalities"] as? [String]) ?? []
            let types = (entry["inferenceTypesSupported"] as? [String]) ?? []
            let name = (entry["modelName"] as? String) ?? id
            map[id] = FoundationInfo(
                id: id,
                name: name,
                isActive: lifecycle == "ACTIVE",
                supportsText: inputs.contains("TEXT") && outputs.contains("TEXT"),
                supportsImages: inputs.contains("IMAGE"),
                onDemand: types.contains("ON_DEMAND")
            )
        }
        return map
    }

    /// Parses `list-inference-profiles` output, cross-referencing `list-foundation-models` when
    /// available to exclude Legacy/EOL models, attach image modality info, and include active
    /// on-demand foundation models (e.g. DeepSeek V3.2, Qwen3 Coder, Kimi K2.5, Mistral Large 3).
    nonisolated static func parseInferenceProfiles(_ data: Data) -> [BedrockModel] {
        parseCatalog(inferenceProfiles: data, foundationModels: nil)
    }

    nonisolated static func parseCatalog(inferenceProfiles: Data, foundationModels: Data?) -> [BedrockModel] {
        guard let root = try? JSONSerialization.jsonObject(with: inferenceProfiles) as? [String: Any],
              let list = root["inferenceProfileSummaries"] as? [[String: Any]] else { return [] }
        let foundations = parseFoundationModels(foundationModels)
        let hasFoundationCatalog = !foundations.isEmpty

        // Deduplicate us.* vs global.*, preferring us.* when both exist.
        var bySuffix: [String: (id: String, rawName: String, isUS: Bool, supportsImages: Bool)] = [:]
        for entry in list {
            guard (entry["status"] as? String) == "ACTIVE",
                  let id = entry["inferenceProfileId"] as? String else { continue }
            let lower = id.lowercased()
            guard lower.hasPrefix("us.") || lower.hasPrefix("global.") else { continue }
            if excludedFragments.contains(where: { lower.contains($0) }) { continue }
            let suffix = String(id.drop(while: { $0 != "." }).dropFirst())
            var supportsImg = supportsImages(for: id)
            if hasFoundationCatalog {
                // Drop EOL models missing from foundation catalog and LEGACY models.
                guard let info = foundations[suffix], info.isActive, info.supportsText else { continue }
                supportsImg = info.supportsImages
            }
            let isUS = lower.hasPrefix("us.")
            let rawName = (entry["inferenceProfileName"] as? String) ?? id
            if let existing = bySuffix[suffix], existing.isUS, !isUS { continue }
            bySuffix[suffix] = (id, rawName, isUS, supportsImg)
        }

        // Also include active on-demand foundation models that don't have a us.*/global.* profile.
        if hasFoundationCatalog {
            for info in foundations.values where info.isActive && info.supportsText && info.onDemand {
                guard bySuffix[info.id] == nil else { continue }
                let lower = info.id.lowercased()
                if excludedFragments.contains(where: { lower.contains($0) }) { continue }
                // Skip throughput/context-variant suffixes like ":128k".
                if info.id.components(separatedBy: ":").count > 2 { continue }
                bySuffix[info.id] = (info.id, info.name, true, info.supportsImages)
            }
        }

        let recRank = Dictionary(uniqueKeysWithValues: recommendedIDs.enumerated().map { ($0.element, $0.offset) })
        let models: [BedrockModel] = bySuffix.values.map { item in
            let cleaned = cleanName(fromID: item.id, rawName: item.rawName)
            let claude = isClaudeModel(item.id)
            return BedrockModel(
                id: item.id,
                name: cleaned.name,
                provider: cleaned.provider,
                isClaude: claude,
                recommended: recRank[item.id] != nil,
                supportsImages: item.supportsImages
            )
        }
        return models.sorted { a, b in
            if a.recommended != b.recommended { return a.recommended }
            if let ra = recRank[a.id], let rb = recRank[b.id] { return ra < rb }
            if a.isClaude != b.isClaude { return a.isClaude }
            if a.provider != b.provider { return a.provider < b.provider }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    nonisolated static func cleanName(fromID id: String, rawName: String?) -> (name: String, provider: String) {
        let lower = id.lowercased()
        let provider: String
        if lower.contains(".anthropic.") || lower.hasPrefix("anthropic.") { provider = "Anthropic" }
        else if lower.contains(".amazon.") || lower.hasPrefix("amazon.") { provider = "Amazon" }
        else if lower.contains(".meta.") || lower.hasPrefix("meta.") { provider = "Meta" }
        else if lower.contains(".openai.") || lower.hasPrefix("openai.") { provider = "OpenAI" }
        else if lower.contains(".deepseek.") || lower.hasPrefix("deepseek.") { provider = "DeepSeek" }
        else if lower.contains(".qwen.") || lower.hasPrefix("qwen.") { provider = "Qwen" }
        else if lower.contains(".minimax.") || lower.hasPrefix("minimax.") { provider = "MiniMax" }
        else if lower.contains(".google.") || lower.hasPrefix("google.") { provider = "Google" }
        else if lower.contains(".nvidia.") || lower.hasPrefix("nvidia.") { provider = "NVIDIA" }
        else if lower.contains(".xai.") || lower.hasPrefix("xai.") { provider = "xAI" }
        else if lower.contains(".mistral.") || lower.hasPrefix("mistral.") { provider = "Mistral" }
        else if lower.contains(".moonshotai.") || lower.hasPrefix("moonshotai.") || lower.hasPrefix("moonshot.") { provider = "Moonshot" }
        else if lower.contains(".zai.") || lower.hasPrefix("zai.") { provider = "Z.AI" }
        else if lower.contains(".writer.") || lower.hasPrefix("writer.") { provider = "Writer" }
        else { provider = "Bedrock" }

        var name = (rawName ?? id).trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["US ", "GLOBAL ", "Global "] {
            if name.hasPrefix(prefix) { name = String(name.dropFirst(prefix.count)) }
        }
        for vendorPrefix in ["Anthropic ", "Meta ", "OpenAI ", "xAI ", "Moonshot AI ", "Z.AI ", "Mistral ", "Writer "] {
            if name.hasPrefix(vendorPrefix) { name = String(name.dropFirst(vendorPrefix.count)) }
        }
        if name.hasPrefix("Amazon Nova") { name = String(name.dropFirst("Amazon ".count)) }
        if name.hasSuffix(" Instruct") { name = String(name.dropLast(" Instruct".count)) }
        if name == id {
            // Fallback formatting when no raw name was supplied.
            let stripped = id
                .replacingOccurrences(of: #"^(us|global)\.[a-z0-9-]+\."#, with: "", options: .regularExpression)
                .replacingOccurrences(of: #"-v\d+:\d+$"#, with: "", options: .regularExpression)
                .replacingOccurrences(of: #"-\d{8}$"#, with: "", options: .regularExpression)
            name = stripped.replacingOccurrences(of: "-", with: " ").capitalized
        }
        return (name, provider)
    }

    nonisolated static func runAWS(_ binary: String, arguments: [String]) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: binary)
                process.arguments = arguments
                process.environment = BinaryLocator.environment
                let out = Pipe()
                let err = Pipe()
                process.standardOutput = out
                process.standardError = err
                do {
                    try process.run()
                } catch {
                    continuation.resume(throwing: error)
                    return
                }
                let outData = out.fileHandleForReading.readDataToEndOfFile()
                let errData = err.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                if process.terminationStatus == 0 {
                    continuation.resume(returning: outData)
                } else {
                    let message = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                    continuation.resume(throwing: ClaudeCodeError(message: message.isEmpty ? "aws exited with status \(process.terminationStatus)" : message))
                }
            }
        }
    }
}

// MARK: - AWS Credentials & SigV4

struct BedrockCredentials: Sendable {
    var accessKeyID: String
    var secretAccessKey: String
    var sessionToken: String?
    var expiration: Date?

    var isNearExpiry: Bool {
        guard let expiration else { return false }
        return expiration.timeIntervalSinceNow < 300
    }
}

actor BedrockCredentialsCache {
    static let shared = BedrockCredentialsCache()
    private var cached: [String: BedrockCredentials] = [:]

    func credentials(for profile: String, forceRefresh: Bool = false) async throws -> BedrockCredentials {
        if !forceRefresh, let current = cached[profile], !current.isNearExpiry { return current }
        guard let aws = BedrockModels.locateAWSBinary() else {
            throw ClaudeCodeError(message: "AWS CLI (`aws`) not found. Install AWS CLI v2 and run `aws login --profile \(profile)`.")
        }
        let data = try await BedrockModels.runAWS(aws, arguments: [
            "configure", "export-credentials", "--profile", profile, "--format", "process"
        ])
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let accessKey = obj["AccessKeyId"] as? String,
              let secretKey = obj["SecretAccessKey"] as? String else {
            throw ClaudeCodeError(message: "Couldn't read AWS credentials for profile '\(profile)'. Run `aws login --profile \(profile)`.")
        }
        let token = obj["SessionToken"] as? String
        let expStr = obj["Expiration"] as? String
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let exp = expStr.flatMap { formatter.date(from: $0) ?? ISO8601DateFormatter().date(from: $0) }
        let creds = BedrockCredentials(accessKeyID: accessKey, secretAccessKey: secretKey, sessionToken: token, expiration: exp)
        cached[profile] = creds
        return creds
    }
}

enum BedrockSigV4 {
    /// AWS SigV4 signing for `bedrock-runtime` requests (non-S3 double-encoded URI segments).
    static func signedRequest(
        method: String = "POST",
        region: String,
        modelID: String,
        action: String,
        body: Data,
        credentials: BedrockCredentials,
        date: Date = Date()
    ) -> URLRequest {
        let host = "bedrock-runtime.\(region).amazonaws.com"
        let encodedModel = awsURIEncode(modelID)
        let wirePath = "/model/\(encodedModel)/\(action)"
        // Non-S3 SigV4 canonical URI double-encodes path segments.
        let canonicalURI = "/model/\(awsURIEncode(encodedModel))/\(action)"
        let url = URL(string: "https://\(host)\(wirePath)")!

        let amzDateFormatter = DateFormatter()
        amzDateFormatter.locale = Locale(identifier: "en_US_POSIX")
        amzDateFormatter.timeZone = TimeZone(secondsFromGMT: 0)
        amzDateFormatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        let amzDate = amzDateFormatter.string(from: date)
        let dateStamp = String(amzDate.prefix(8))

        let payloadHash = sha256Hex(body)
        var headers: [(String, String)] = [
            ("content-type", "application/json"),
            ("host", host),
            ("x-amz-content-sha256", payloadHash),
            ("x-amz-date", amzDate),
        ]
        if let token = credentials.sessionToken, !token.isEmpty {
            headers.append(("x-amz-security-token", token))
        }
        headers.sort { $0.0 < $1.0 }
        let canonicalHeaders = headers.map { "\($0.0):\($0.1)\n" }.joined()
        let signedHeaders = headers.map(\.0).joined(separator: ";")
        let canonicalRequest = [method, canonicalURI, "", canonicalHeaders, signedHeaders, payloadHash].joined(separator: "\n")

        let scope = "\(dateStamp)/\(region)/bedrock/aws4_request"
        let stringToSign = ["AWS4-HMAC-SHA256", amzDate, scope, sha256Hex(Data(canonicalRequest.utf8))].joined(separator: "\n")

        let kDate = hmac(key: Data("AWS4\(credentials.secretAccessKey)".utf8), message: dateStamp)
        let kRegion = hmac(key: kDate, message: region)
        let kService = hmac(key: kRegion, message: "bedrock")
        let kSigning = hmac(key: kService, message: "aws4_request")
        let signature = hmac(key: kSigning, message: stringToSign).map { String(format: "%02x", $0) }.joined()
        let authorization = "AWS4-HMAC-SHA256 Credential=\(credentials.accessKeyID)/\(scope), SignedHeaders=\(signedHeaders), Signature=\(signature)"

        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpBody = body
        request.timeoutInterval = 300
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(host, forHTTPHeaderField: "Host")
        request.setValue(amzDate, forHTTPHeaderField: "X-Amz-Date")
        request.setValue(payloadHash, forHTTPHeaderField: "X-Amz-Content-Sha256")
        if let token = credentials.sessionToken, !token.isEmpty {
            request.setValue(token, forHTTPHeaderField: "X-Amz-Security-Token")
        }
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        return request
    }

    static func awsURIEncode(_ value: String) -> String {
        var out = ""
        for byte in value.utf8 {
            let isUnreserved = (byte >= 0x41 && byte <= 0x5A) // A-Z
                || (byte >= 0x61 && byte <= 0x7A)             // a-z
                || (byte >= 0x30 && byte <= 0x39)             // 0-9
                || byte == 0x2D || byte == 0x5F || byte == 0x2E || byte == 0x7E // - _ . ~
            if isUnreserved {
                out.append(Character(UnicodeScalar(byte)))
            } else {
                out.append(String(format: "%%%02X", byte))
            }
        }
        return out
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func hmac(key: Data, message: String) -> Data {
        let mac = HMAC<SHA256>.authenticationCode(for: Data(message.utf8), using: SymmetricKey(data: key))
        return Data(mac)
    }
}

// MARK: - Anthropic Messages <-> Bedrock Converse Codec

enum BedrockConverseCodec {
    /// Output token cap per Bedrock model family. Nova v1 models max out at 5,120 and Llama 3
    /// models at 8,192; Ergo, Nova 2, DeepSeek, Qwen, Kimi, and Mistral Large 3 handle 16,384+.
    static func maxOutputTokens(for modelID: String) -> Int {
        let lower = modelID.lowercased()
        if lower.contains("nova-micro") || lower.contains("nova-lite") || lower.contains("nova-pro") {
            return 5120
        }
        if lower.contains("llama3") {
            return 8192
        }
        return 16384
    }

    /// Translates an Anthropic `/v1/messages` request JSON object into a Bedrock Converse / ConverseStream payload.
    /// When `supportsImages` is false, image blocks (in user messages or tool results) are replaced with a text
    /// placeholder so text-only models like Amazon Ergo don't fail with HTTP 400 when reading images.
    static func toConverseRequest(from anthropic: [String: Any], fallbackModel: String, supportsImages: Bool = true) -> (modelID: String, payload: [String: Any], stream: Bool, hasImages: Bool) {
        let modelID = (anthropic["model"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? fallbackModel
        let stream = (anthropic["stream"] as? Bool) ?? false
        var hasImages = false

        var body: [String: Any] = [:]

        // System prompt
        var systemBlocks: [[String: Any]] = []
        if let sys = anthropic["system"] as? String, !sys.isEmpty {
            systemBlocks.append(["text": sys])
        } else if let blocks = anthropic["system"] as? [[String: Any]] {
            for block in blocks {
                if let text = block["text"] as? String, !text.isEmpty {
                    systemBlocks.append(["text": text])
                }
            }
        }
        if !systemBlocks.isEmpty { body["system"] = systemBlocks }

        // Messages (Converse requires strictly alternating user/assistant messages and non-empty text blocks)
        var converseMessages: [[String: Any]] = []
        for rawMsg in (anthropic["messages"] as? [[String: Any]]) ?? [] {
            let role = (rawMsg["role"] as? String) == "assistant" ? "assistant" : "user"
            var converted: [[String: Any]] = []
            if let text = rawMsg["content"] as? String {
                if !text.isEmpty { converted.append(["text": text]) }
            } else if let blocks = rawMsg["content"] as? [[String: Any]] {
                for block in blocks {
                    let type = block["type"] as? String ?? ""
                    switch type {
                    case "text":
                        if let text = block["text"] as? String, !text.isEmpty {
                            converted.append(["text": text])
                        }
                    case "image":
                        if let source = block["source"] as? [String: Any],
                           (source["type"] as? String) == "base64",
                           let base64 = source["data"] as? String, !base64.isEmpty {
                            if supportsImages {
                                hasImages = true
                                let mediaType = (source["media_type"] as? String ?? "image/png").lowercased()
                                let format: String
                                if mediaType.contains("jpeg") || mediaType.contains("jpg") { format = "jpeg" }
                                else if mediaType.contains("gif") { format = "gif" }
                                else if mediaType.contains("webp") { format = "webp" }
                                else { format = "png" }
                                converted.append(["image": ["format": format, "source": ["bytes": base64]]])
                            } else {
                                converted.append(["text": "[Image omitted: \(modelID) does not support image input]"])
                            }
                        }
                    case "tool_use":
                        if let id = block["id"] as? String, let name = block["name"] as? String {
                            let input = (block["input"] as? [String: Any]) ?? [:]
                            converted.append(["toolUse": ["toolUseId": id, "name": name, "input": input]])
                        }
                    case "tool_result":
                        if let id = block["tool_use_id"] as? String {
                            var resultContent: [[String: Any]] = []
                            if let s = block["content"] as? String {
                                resultContent.append(["text": s.isEmpty ? "(empty)" : s])
                            } else if let arr = block["content"] as? [[String: Any]] {
                                for item in arr {
                                    if let t = item["text"] as? String, !t.isEmpty {
                                        resultContent.append(["text": t])
                                    } else if (item["type"] as? String) == "image",
                                              let source = item["source"] as? [String: Any],
                                              let base64 = source["data"] as? String, !base64.isEmpty {
                                        if supportsImages {
                                            hasImages = true
                                            let mediaType = (source["media_type"] as? String ?? "image/png").lowercased()
                                            let format = mediaType.contains("jpeg") || mediaType.contains("jpg") ? "jpeg"
                                                : mediaType.contains("webp") ? "webp"
                                                : mediaType.contains("gif") ? "gif" : "png"
                                            resultContent.append(["image": ["format": format, "source": ["bytes": base64]]])
                                        } else {
                                            resultContent.append(["text": "[Image omitted: \(modelID) does not support image input]"])
                                        }
                                    }
                                }
                            }
                            if resultContent.isEmpty { resultContent.append(["text": "(ok)"]) }
                            var tr: [String: Any] = ["toolUseId": id, "content": resultContent]
                            if (block["is_error"] as? Bool) == true { tr["status"] = "error" }
                            converted.append(["toolResult": tr])
                        }
                    default:
                        // Skip thinking/signature blocks that non-Claude models do not accept.
                        break
                    }
                }
            }
            if converted.isEmpty { converted.append(["text": " "]) }
            if var last = converseMessages.last, (last["role"] as? String) == role,
               var lastContent = last["content"] as? [[String: Any]] {
                lastContent.append(contentsOf: converted)
                last["content"] = lastContent
                converseMessages[converseMessages.count - 1] = last
            } else {
                converseMessages.append(["role": role, "content": converted])
            }
        }
        body["messages"] = converseMessages

        // Inference config (always set maxTokens explicitly per AWS Bedrock quota best practices)
        var inferenceConfig: [String: Any] = [:]
        let cap = maxOutputTokens(for: modelID)
        let requestedMax = (anthropic["max_tokens"] as? Int) ?? cap
        inferenceConfig["maxTokens"] = min(max(requestedMax, 1), cap)
        if let temp = anthropic["temperature"] as? Double { inferenceConfig["temperature"] = temp }
        if let topP = anthropic["top_p"] as? Double { inferenceConfig["topP"] = topP }
        if let stops = anthropic["stop_sequences"] as? [String], !stops.isEmpty { inferenceConfig["stopSequences"] = stops }
        body["inferenceConfig"] = inferenceConfig

        // Tool config
        if let rawTools = anthropic["tools"] as? [[String: Any]], !rawTools.isEmpty {
            var toolSpecs: [[String: Any]] = []
            for tool in rawTools {
                guard let name = tool["name"] as? String, !name.isEmpty,
                      var schema = tool["input_schema"] as? [String: Any] else { continue }
                if schema["type"] == nil { schema["type"] = "object" }
                if (schema["type"] as? String) == "object", schema["properties"] == nil { schema["properties"] = [String: Any]() }
                let desc = (tool["description"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? name
                toolSpecs.append([
                    "toolSpec": [
                        "name": name,
                        "description": String(desc.prefix(1024)),
                        "inputSchema": ["json": schema],
                    ]
                ])
            }
            if !toolSpecs.isEmpty {
                var toolConfig: [String: Any] = ["tools": toolSpecs]
                if let choice = anthropic["tool_choice"] as? [String: Any], let ctype = choice["type"] as? String {
                    switch ctype {
                    case "any": toolConfig["toolChoice"] = ["any": [String: Any]()]
                    case "tool":
                        if let name = choice["name"] as? String { toolConfig["toolChoice"] = ["tool": ["name": name]] }
                    default: toolConfig["toolChoice"] = ["auto": [String: Any]()]
                    }
                }
                body["toolConfig"] = toolConfig
            }
        }
        return (modelID, body, stream, hasImages)
    }

    /// Translates a non-streaming Bedrock `/converse` JSON response into an Anthropic Message object.
    static func toAnthropicResponse(from converse: [String: Any], modelID: String) -> [String: Any] {
        let output = converse["output"] as? [String: Any]
        let message = output?["message"] as? [String: Any]
        let rawBlocks = (message?["content"] as? [[String: Any]]) ?? []
        var content: [[String: Any]] = []
        for block in rawBlocks {
            if let text = block["text"] as? String {
                content.append(["type": "text", "text": text])
            } else if let rc = block["reasoningContent"] as? [String: Any],
                      let rt = rc["reasoningText"] as? [String: Any],
                      let text = rt["text"] as? String {
                content.append(["type": "thinking", "thinking": text])
            } else if let tu = block["toolUse"] as? [String: Any],
                      let id = tu["toolUseId"] as? String,
                      let name = tu["name"] as? String {
                content.append(["type": "tool_use", "id": id, "name": name, "input": tu["input"] ?? [String: Any]()])
            }
        }
        if content.isEmpty { content.append(["type": "text", "text": ""]) }
        let usage = converse["usage"] as? [String: Any]
        let inputTokens = (usage?["inputTokens"] as? Int) ?? 0
        let outputTokens = (usage?["outputTokens"] as? Int) ?? 0
        return [
            "id": "msg_bedrock_\(UUID().uuidString.prefix(12))",
            "type": "message",
            "role": "assistant",
            "model": modelID,
            "content": content,
            "stop_reason": mapStopReason(converse["stopReason"] as? String),
            "stop_sequence": NSNull(),
            "usage": ["input_tokens": inputTokens, "output_tokens": outputTokens],
        ]
    }

    static func mapStopReason(_ reason: String?) -> String {
        switch reason {
        case "tool_use": "tool_use"
        case "max_tokens", "model_context_window_exceeded": "max_tokens"
        case "stop_sequence": "stop_sequence"
        default: "end_turn"
        }
    }

    // MARK: - AWS Binary EventStream Decoder

    struct EventStreamFrame: Equatable, Sendable {
        var messageType: String
        var eventType: String
        var payload: Data
    }

    struct EventStreamDecoder {
        private var buffer: [UInt8] = []
        private var readOffset = 0

        mutating func appendByte(_ byte: UInt8) -> EventStreamFrame? {
            buffer.append(byte)
            return decodeNextFrame()
        }

        mutating func append(_ chunk: Data) -> [EventStreamFrame] {
            buffer.append(contentsOf: chunk)
            var frames: [EventStreamFrame] = []
            while let frame = decodeNextFrame() {
                frames.append(frame)
            }
            return frames
        }

        private mutating func decodeNextFrame() -> EventStreamFrame? {
            let available = buffer.count - readOffset
            guard available >= 16 else { return nil }
            let totalLen = Int(readUInt32BE(at: readOffset))
            let headersLen = Int(readUInt32BE(at: readOffset + 4))
            guard totalLen >= 16, headersLen >= 0, 12 + headersLen + 4 <= totalLen else {
                buffer.removeAll(keepingCapacity: true)
                readOffset = 0
                return nil
            }
            guard available >= totalLen else { return nil }
            let frameStart = readOffset
            readOffset += totalLen

            let headersSlice = buffer[(frameStart + 12)..<(frameStart + 12 + headersLen)]
            let payloadEnd = frameStart + totalLen - 4
            let payload = Data(buffer[(frameStart + 12 + headersLen)..<payloadEnd])
            let headers = parseHeaders(headersSlice)

            if readOffset == buffer.count {
                buffer.removeAll(keepingCapacity: true)
                readOffset = 0
            } else if readOffset >= 4096 {
                buffer.removeFirst(readOffset)
                readOffset = 0
            }

            return EventStreamFrame(
                messageType: headers[":message-type"] ?? "event",
                eventType: headers[":event-type"] ?? headers[":exception-type"] ?? "",
                payload: payload
            )
        }

        private func readUInt32BE(at i: Int) -> UInt32 {
            (UInt32(buffer[i]) << 24) | (UInt32(buffer[i + 1]) << 16) | (UInt32(buffer[i + 2]) << 8) | UInt32(buffer[i + 3])
        }

        private func parseHeaders(_ data: ArraySlice<UInt8>) -> [String: String] {
            var result: [String: String] = [:]
            var pos = data.startIndex
            let end = data.endIndex
            while pos < end {
                let nameLen = Int(data[pos]); pos += 1
                guard pos + nameLen < end else { break }
                let name = String(decoding: data[pos..<(pos + nameLen)], as: UTF8.self)
                pos += nameLen
                let valueType = data[pos]; pos += 1
                switch valueType {
                case 0, 1: // bool true/false (no extra bytes)
                    break
                case 2: pos += 1 // byte
                case 3: pos += 2 // short
                case 4: pos += 4 // int
                case 5, 8: pos += 8 // long / timestamp
                case 6: // byte array
                    guard pos + 2 <= end else { return result }
                    let len = (Int(data[pos]) << 8) | Int(data[pos + 1]); pos += 2 + len
                case 7: // UTF-8 string
                    guard pos + 2 <= end else { return result }
                    let len = (Int(data[pos]) << 8) | Int(data[pos + 1]); pos += 2
                    guard pos + len <= end else { return result }
                    result[name] = String(decoding: data[pos..<(pos + len)], as: UTF8.self)
                    pos += len
                case 9: pos += 16 // UUID
                default: return result
                }
            }
            return result
        }
    }

    // MARK: - ConverseStream -> Anthropic SSE Translator

    struct StreamTranslator {
        let modelID: String
        let messageID: String
        private var started = false
        private var nextBlockIndex = 0
        private var openBlockByBedrockIndex: [Int: (anthropicIndex: Int, kind: String)] = [:]
        private var stopReason = "end_turn"
        private var inputTokens = 0
        private var outputTokens = 0
        private var finished = false

        init(modelID: String, messageID: String = "msg_bedrock_\(UUID().uuidString.prefix(12))") {
            self.modelID = modelID
            self.messageID = messageID
        }

        mutating func handle(_ frame: EventStreamFrame) -> [String] {
            if frame.messageType == "exception" {
                let obj = (try? JSONSerialization.jsonObject(with: frame.payload) as? [String: Any]) ?? [:]
                let msg = (obj["message"] as? String) ?? String(decoding: frame.payload, as: UTF8.self)
                return [sse("error", ["type": "error", "error": ["type": "api_error", "message": "\(frame.eventType): \(msg)"]])]
            }
            guard let json = (try? JSONSerialization.jsonObject(with: frame.payload) as? [String: Any]) else { return [] }
            var events: [String] = []

            func ensureStarted() {
                guard !started else { return }
                started = true
                events.append(sse("message_start", [
                    "type": "message_start",
                    "message": [
                        "id": messageID, "type": "message", "role": "assistant", "model": modelID,
                        "content": [Any](), "stop_reason": NSNull(), "stop_sequence": NSNull(),
                        "usage": ["input_tokens": 0, "output_tokens": 0],
                    ] as [String: Any],
                ]))
            }

            switch frame.eventType {
            case "messageStart":
                ensureStarted()

            case "contentBlockStart":
                ensureStarted()
                let bIdx = (json["contentBlockIndex"] as? Int) ?? 0
                if let start = json["start"] as? [String: Any],
                   let tu = start["toolUse"] as? [String: Any],
                   let id = tu["toolUseId"] as? String,
                   let name = tu["name"] as? String {
                    let aIdx = nextBlockIndex; nextBlockIndex += 1
                    openBlockByBedrockIndex[bIdx] = (aIdx, "tool_use")
                    events.append(sse("content_block_start", [
                        "type": "content_block_start", "index": aIdx,
                        "content_block": ["type": "tool_use", "id": id, "name": name, "input": [String: Any]()],
                    ]))
                }

            case "contentBlockDelta":
                ensureStarted()
                let bIdx = (json["contentBlockIndex"] as? Int) ?? 0
                guard let delta = json["delta"] as? [String: Any] else { break }
                if let text = delta["text"] as? String {
                    let aIdx: Int
                    if let existing = openBlockByBedrockIndex[bIdx] {
                        aIdx = existing.anthropicIndex
                    } else {
                        aIdx = nextBlockIndex; nextBlockIndex += 1
                        openBlockByBedrockIndex[bIdx] = (aIdx, "text")
                        events.append(sse("content_block_start", [
                            "type": "content_block_start", "index": aIdx,
                            "content_block": ["type": "text", "text": ""],
                        ]))
                    }
                    events.append(sse("content_block_delta", [
                        "type": "content_block_delta", "index": aIdx,
                        "delta": ["type": "text_delta", "text": text],
                    ]))
                } else if let rc = delta["reasoningContent"] as? [String: Any],
                          let text = rc["text"] as? String, !text.isEmpty {
                    let aIdx: Int
                    if let existing = openBlockByBedrockIndex[bIdx] {
                        aIdx = existing.anthropicIndex
                    } else {
                        aIdx = nextBlockIndex; nextBlockIndex += 1
                        openBlockByBedrockIndex[bIdx] = (aIdx, "thinking")
                        events.append(sse("content_block_start", [
                            "type": "content_block_start", "index": aIdx,
                            "content_block": ["type": "thinking", "thinking": ""],
                        ]))
                    }
                    events.append(sse("content_block_delta", [
                        "type": "content_block_delta", "index": aIdx,
                        "delta": ["type": "thinking_delta", "thinking": text],
                    ]))
                } else if let tu = delta["toolUse"] as? [String: Any],
                          let partial = tu["input"] as? String,
                          let existing = openBlockByBedrockIndex[bIdx] {
                    events.append(sse("content_block_delta", [
                        "type": "content_block_delta", "index": existing.anthropicIndex,
                        "delta": ["type": "input_json_delta", "partial_json": partial],
                    ]))
                }

            case "contentBlockStop":
                let bIdx = (json["contentBlockIndex"] as? Int) ?? 0
                if let existing = openBlockByBedrockIndex.removeValue(forKey: bIdx) {
                    events.append(sse("content_block_stop", ["type": "content_block_stop", "index": existing.anthropicIndex]))
                }

            case "messageStop":
                stopReason = BedrockConverseCodec.mapStopReason(json["stopReason"] as? String)

            case "metadata":
                if let usage = json["usage"] as? [String: Any] {
                    inputTokens = (usage["inputTokens"] as? Int) ?? inputTokens
                    outputTokens = (usage["outputTokens"] as? Int) ?? outputTokens
                }
                events.append(contentsOf: finish())

            default:
                break
            }
            return events
        }

        mutating func finish() -> [String] {
            guard !finished else { return [] }
            finished = true
            var events: [String] = []
            if !started {
                started = true
                events.append(sse("message_start", [
                    "type": "message_start",
                    "message": [
                        "id": messageID, "type": "message", "role": "assistant", "model": modelID,
                        "content": [Any](), "stop_reason": NSNull(), "stop_sequence": NSNull(),
                        "usage": ["input_tokens": inputTokens, "output_tokens": 0],
                    ] as [String: Any],
                ]))
            }
            for (_, open) in openBlockByBedrockIndex.sorted(by: { $0.value.anthropicIndex < $1.value.anthropicIndex }) {
                events.append(sse("content_block_stop", ["type": "content_block_stop", "index": open.anthropicIndex]))
            }
            openBlockByBedrockIndex.removeAll()
            events.append(sse("message_delta", [
                "type": "message_delta",
                "delta": ["stop_reason": stopReason, "stop_sequence": NSNull()] as [String: Any],
                "usage": ["input_tokens": inputTokens, "output_tokens": outputTokens],
            ]))
            events.append(sse("message_stop", ["type": "message_stop"]))
            return events
        }

        private func sse(_ event: String, _ object: [String: Any]) -> String {
            let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
            let json = String(decoding: data, as: UTF8.self)
            return "event: \(event)\ndata: \(json)\n\n"
        }
    }
}

// MARK: - Local Loopback Bridge (for non-Claude Bedrock models through Claude Code)

/// Local loopback HTTP server (`127.0.0.1`) that translates Anthropic Messages API calls from
/// Claude Code into SigV4-signed Amazon Bedrock Converse / ConverseStream calls so any Bedrock
/// model (Amazon Nova, Ergo, Meta Llama, DeepSeek, GPT, Grok, Kimi, Mistral, etc.) works with
/// Claude Code's full agent loop, streaming, and tools.
final class BedrockBridge: @unchecked Sendable {
    static let shared = BedrockBridge()

    let token = "bedrock-\(UUID().uuidString)"
    private let queue = DispatchQueue(label: "com.shelbyklein.chatterbox.bedrock-bridge")
    private let lock = NSLock()
    private var listener: NWListener?
    private var port: UInt16 = 0

    var baseURL: String? {
        lock.withLock { port > 0 ? "http://127.0.0.1:\(port)" : nil }
    }

    func ensureStarted() async throws -> String {
        if let existing = baseURL { return existing }
        return try await withCheckedThrowingContinuation { continuation in
            queue.async {
                if let existing = self.baseURL {
                    continuation.resume(returning: existing)
                    return
                }
                do {
                    let params = NWParameters.tcp
                    params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
                    let listener = try NWListener(using: params)
                    var settled = false
                    listener.stateUpdateHandler = { state in
                        switch state {
                        case .ready:
                            guard !settled else { return }
                            settled = true
                            let bound = listener.port?.rawValue ?? 0
                            self.lock.withLock {
                                self.listener = listener
                                self.port = bound
                            }
                            continuation.resume(returning: "http://127.0.0.1:\(bound)")
                        case .failed(let error):
                            guard !settled else { return }
                            settled = true
                            continuation.resume(throwing: error)
                        default:
                            break
                        }
                    }
                    listener.newConnectionHandler = { [weak self = self] conn in
                        self?.handle(connection: conn)
                    }
                    listener.start(queue: self.queue)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func handle(connection: NWConnection) {
        connection.start(queue: queue)
        readHTTPRequest(from: connection, buffer: RequestBuffer()) { [weak self] request in
            guard let self else { connection.cancel(); return }
            guard let request else {
                self.sendJSON(connection, status: 400, object: ["type": "error", "error": ["type": "invalid_request_error", "message": "Malformed HTTP request"]])
                return
            }
            let auth = request.headers["x-api-key"]
                ?? request.headers["authorization"]?.replacingOccurrences(of: "Bearer ", with: "")
            guard auth == self.token else {
                self.sendJSON(connection, status: 401, object: ["type": "error", "error": ["type": "authentication_error", "message": "Invalid bridge token"]])
                return
            }
            let path = request.path.split(separator: "?").first.map(String.init) ?? request.path
            if path == "/v1/messages/count_tokens" {
                let approx = max(1, request.body.count / 4)
                self.sendJSON(connection, status: 200, object: ["input_tokens": approx])
                return
            }
            guard request.method == "POST", path == "/v1/messages" else {
                self.sendJSON(connection, status: 404, object: ["type": "error", "error": ["type": "not_found_error", "message": "Unknown path \(path)"]])
                return
            }
            Task { await self.proxyMessages(request.body, on: connection) }
        }
    }

    private func proxyMessages(_ bodyData: Data, on connection: NWConnection) async {
        guard let anthropic = try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any] else {
            sendJSON(connection, status: 400, object: ["type": "error", "error": ["type": "invalid_request_error", "message": "Request body was not valid JSON"]])
            return
        }
        let region = BedrockModels.region
        let profile = BedrockModels.profile
        let requestedModel = (anthropic["model"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "us.amazon.nova-2-lite-v1:0"
        let allowImages = BedrockModels.supportsImages(for: requestedModel)
        await sendToBedrock(anthropic: anthropic, fallbackModel: requestedModel, region: region, profile: profile, allowImages: allowImages, on: connection)
    }

    private func sendToBedrock(anthropic: [String: Any], fallbackModel: String, region: String, profile: String, allowImages: Bool, on connection: NWConnection) async {
        let (modelID, conversePayload, stream, hasImages) = BedrockConverseCodec.toConverseRequest(from: anthropic, fallbackModel: fallbackModel, supportsImages: allowImages)
        guard let converseData = try? JSONSerialization.data(withJSONObject: conversePayload) else {
            sendJSON(connection, status: 500, object: ["type": "error", "error": ["type": "api_error", "message": "Failed to encode Bedrock Converse request"]])
            return
        }

        do {
            let creds = try await BedrockCredentialsCache.shared.credentials(for: profile)
            if stream {
                let signed = BedrockSigV4.signedRequest(region: region, modelID: modelID, action: "converse-stream", body: converseData, credentials: creds)
                let (bytes, response) = try await URLSession.shared.bytes(for: signed)
                guard let http = response as? HTTPURLResponse else {
                    sendJSON(connection, status: 502, object: ["type": "error", "error": ["type": "api_error", "message": "Unexpected Bedrock response"]])
                    return
                }
                if http.statusCode != 200 {
                    var errData = Data()
                    for try await b in bytes { errData.append(b) }
                    if allowImages && hasImages && http.statusCode == 400 && Self.isUnsupportedImageError(errData) {
                        await sendToBedrock(anthropic: anthropic, fallbackModel: fallbackModel, region: region, profile: profile, allowImages: false, on: connection)
                        return
                    }
                    sendBedrockError(connection, status: http.statusCode, data: errData)
                    return
                }
                let header = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n"
                await sendRaw(connection, Data(header.utf8))
                var decoder = BedrockConverseCodec.EventStreamDecoder()
                var translator = BedrockConverseCodec.StreamTranslator(modelID: modelID)
                for try await byte in bytes {
                    if let frame = decoder.appendByte(byte) {
                        for sse in translator.handle(frame) { await sendRaw(connection, Data(sse.utf8)) }
                    }
                }
                for sse in translator.finish() { await sendRaw(connection, Data(sse.utf8)) }
                connection.cancel()
            } else {
                let signed = BedrockSigV4.signedRequest(region: region, modelID: modelID, action: "converse", body: converseData, credentials: creds)
                let (data, response) = try await URLSession.shared.data(for: signed)
                guard let http = response as? HTTPURLResponse else {
                    sendJSON(connection, status: 502, object: ["type": "error", "error": ["type": "api_error", "message": "Unexpected Bedrock response"]])
                    return
                }
                if http.statusCode != 200 {
                    if allowImages && hasImages && http.statusCode == 400 && Self.isUnsupportedImageError(data) {
                        await sendToBedrock(anthropic: anthropic, fallbackModel: fallbackModel, region: region, profile: profile, allowImages: false, on: connection)
                        return
                    }
                    sendBedrockError(connection, status: http.statusCode, data: data)
                    return
                }
                guard let converse = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    sendJSON(connection, status: 502, object: ["type": "error", "error": ["type": "api_error", "message": "Invalid JSON from Bedrock"]])
                    return
                }
                sendJSON(connection, status: 200, object: BedrockConverseCodec.toAnthropicResponse(from: converse, modelID: modelID))
            }
        } catch {
            sendJSON(connection, status: 502, object: ["type": "error", "error": ["type": "api_error", "message": error.localizedDescription]])
        }
    }

    private static func isUnsupportedImageError(_ data: Data) -> Bool {
        let lower = String(decoding: data, as: UTF8.self).lowercased()
        return lower.contains("image") && (lower.contains("doesn't support") || lower.contains("not support") || lower.contains("unsupported"))
    }

    private func sendBedrockError(_ connection: NWConnection, status: Int, data: Data) {
        let obj = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        let message = (obj["message"] as? String)
            ?? (obj["Message"] as? String)
            ?? String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        sendJSON(connection, status: status, object: [
            "type": "error",
            "error": ["type": status == 429 ? "rate_limit_error" : "api_error", "message": message.isEmpty ? "Bedrock returned HTTP \(status)" : message],
        ])
    }

    private func sendJSON(_ connection: NWConnection, status: Int, object: [String: Any]) {
        let body = (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
        let header = "HTTP/1.1 \(status) \(status == 200 ? "OK" : "Error")\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        var full = Data(header.utf8)
        full.append(body)
        connection.send(content: full, completion: .contentProcessed { _ in connection.cancel() })
    }

    private func sendRaw(_ connection: NWConnection, _ data: Data) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            connection.send(content: data, completion: .contentProcessed { _ in continuation.resume() })
        }
    }

    private struct HTTPRequest {
        var method: String
        var path: String
        var headers: [String: String]
        var body: Data
    }

    private final class RequestBuffer {
        static let maxBytes = 64 * 1024 * 1024
        var data = Data()
        var parsedHead: (method: String, path: String, headers: [String: String], bodyStart: Int, expectedLength: Int?, chunked: Bool)?
    }

    private func readHTTPRequest(from connection: NWConnection, buffer: RequestBuffer, completion: @escaping (HTTPRequest?) -> Void) {
        if let parsed = parseHTTP(buffer) {
            completion(parsed)
            return
        }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else { completion(nil); return }
            if let data { buffer.data.append(data) }
            if buffer.data.count > RequestBuffer.maxBytes {
                completion(nil)
                return
            }
            if let parsed = self.parseHTTP(buffer) {
                completion(parsed)
                return
            }
            if isComplete || error != nil {
                completion(nil)
                return
            }
            self.readHTTPRequest(from: connection, buffer: buffer, completion: completion)
        }
    }

    private func parseHTTP(_ buffer: RequestBuffer) -> HTTPRequest? {
        if buffer.parsedHead == nil {
            guard let sep = buffer.data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
            let headText = String(decoding: buffer.data[..<sep.lowerBound], as: UTF8.self)
            let lines = headText.components(separatedBy: "\r\n")
            guard let requestLine = lines.first else { return nil }
            let parts = requestLine.split(separator: " ")
            guard parts.count >= 2 else { return nil }
            let method = String(parts[0])
            let path = String(parts[1])
            var headers: [String: String] = [:]
            for line in lines.dropFirst() {
                guard let colon = line.firstIndex(of: ":") else { continue }
                let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[key] = value
            }
            let chunked = headers["transfer-encoding"]?.lowercased().contains("chunked") == true
            let expectedLength: Int? = chunked ? nil : (Int(headers["content-length"] ?? "0") ?? 0)
            buffer.parsedHead = (method, path, headers, sep.upperBound, expectedLength, chunked)
        }
        guard let head = buffer.parsedHead else { return nil }
        if head.chunked {
            guard let decoded = decodeChunked(buffer.data[head.bodyStart...]) else { return nil }
            return HTTPRequest(method: head.method, path: head.path, headers: head.headers, body: decoded)
        }
        let expected = head.expectedLength ?? 0
        guard buffer.data.count - head.bodyStart >= expected else { return nil }
        return HTTPRequest(method: head.method, path: head.path, headers: head.headers,
                           body: Data(buffer.data[head.bodyStart..<(head.bodyStart + expected)]))
    }

    private func decodeChunked(_ data: Data.SubSequence) -> Data? {
        var out = Data()
        var pos = data.startIndex
        while true {
            guard let crlf = data[pos...].range(of: Data("\r\n".utf8)) else { return nil }
            let sizeLine = String(decoding: data[pos..<crlf.lowerBound], as: UTF8.self).split(separator: ";").first.map(String.init) ?? ""
            guard let size = Int(sizeLine.trimmingCharacters(in: .whitespaces), radix: 16) else { return nil }
            pos = crlf.upperBound
            if size == 0 {
                // Wait for trailing CRLF after 0-chunk.
                return data[pos...].count >= 2 ? out : nil
            }
            guard data.distance(from: pos, to: data.endIndex) >= size + 2 else { return nil }
            out.append(data[pos..<(pos + size)])
            pos += size + 2
        }
    }
}
