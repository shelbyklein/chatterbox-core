import Foundation

/// Codex's model list, tidied: GPT models first (newest generation at the top), then Claude models
/// (which reach Codex through the proxy) under readable names ("Opus 5.5" for claude-opus-5-5).
/// The current ones are the newest of each core family (plus Codex's current default); older,
/// dated, effort-pinned, and auxiliary variants are for "More Codex models" / "Show all models".
enum CodexModelCatalog {
    struct Entry: Identifiable, Hashable {
        var model: CodexModelInfo
        var name: String
        var isClaude: Bool
        /// The newest of its family (shown without "Show all models").
        var isCurrent: Bool
        var id: String { model.model }
    }

    private static let effortSuffixes: Set<String> = ["low", "medium", "high", "xhigh", "max", "ultra"]
    private static let coreGPTFamilies: [String] = ["sol", "astra", "terra", "luna"]

    /// Chat models only, in order: GPT (newest first), then Claude. `chosen` is always included.
    static func entries(_ models: [CodexModelInfo], chosen: String? = nil) -> [Entry] {
        let usable = models.filter { model in
            if model.model == chosen { return true }
            let lower = model.model.lowercased()
            // Exclude hidden, image-generation, review-only, and Gemini models (Chatterbox has its own Gemini tab).
            if model.hidden { return false }
            if lower.hasPrefix("gpt-image") || lower.contains("-image") || lower == "codex-auto-review" { return false }
            if lower.hasPrefix("gemini") { return false }
            return true
        }
        let usableIDs = Set(usable.map { $0.model.lowercased() })

        var gptNewest: [String: Double] = [:], gptGeneration = 0.0
        var claudeNewest: [String: Double] = [:]
        for model in usable {
            if let parsed = claudeParsed(model.model) {
                if parsed.effortSuffix == nil || !usableIDs.contains(parsed.baseID) {
                    claudeNewest[parsed.family] = max(claudeNewest[parsed.family] ?? 0, parsed.version)
                }
            } else if let (family, version) = gpt(model.model) ?? gpt(model.displayName) {
                gptNewest[family] = max(gptNewest[family] ?? 0, version)
                gptGeneration = max(gptGeneration, version.rounded(.down))
            }
        }

        let all = usable.map { model -> Entry in
            if let parsed = claudeParsed(model.model) {
                let hasBase = parsed.effortSuffix != nil && usableIDs.contains(parsed.baseID)
                // Claude 3, dated releases, and effort-suffixed duplicates (e.g. claude-opus-5-5-high) are not primary.
                let current = !hasBase && parsed.version >= (claudeNewest[parsed.family] ?? 0) && parsed.version >= 4
                let display = parsed.effortSuffix.map { "\(parsed.family) \(format(parsed.version)) (\($0))" }
                    ?? "\(parsed.family) \(format(parsed.version))"
                return Entry(model: model, name: display, isClaude: true, isCurrent: current)
            }
            let display = prettyGPTName(model)
            let current: Bool
            if model.isDefault {
                current = true
            } else if let (family, version) = gpt(model.model) ?? gpt(model.displayName) {
                let isCore = family.isEmpty || coreGPTFamilies.contains(family)
                current = isCore && version >= (gptNewest[family] ?? 0) && version.rounded(.down) >= gptGeneration
            } else {
                current = false
            }
            return Entry(model: model, name: display, isClaude: false, isCurrent: current)
        }

        let gptEntries = all.filter { !$0.isClaude }.sorted { lhs, rhs in
            let lg = gpt(lhs.model.model) ?? gpt(lhs.model.displayName)
            let rg = gpt(rhs.model.model) ?? gpt(rhs.model.displayName)
            let lv = lg?.1 ?? 0, rv = rg?.1 ?? 0
            if lv != rv { return lv > rv }
            let lo = gptFamilyOrder(lg?.0 ?? ""), ro = gptFamilyOrder(rg?.0 ?? "")
            if lo != ro { return lo < ro }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
        let claudeEntries = all.filter(\.isClaude).sorted { lhs, rhs in
            let lo = order(lhs.name), ro = order(rhs.name)
            if lo != ro { return lo < ro }
            let lv = claudeParsed(lhs.model.model)?.version ?? 0
            let rv = claudeParsed(rhs.model.model)?.version ?? 0
            if lv != rv { return lv > rv }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
        return gptEntries + claudeEntries
    }

    /// Display name for a Codex model id: "Opus 5.5" for a Claude model, pretty GPT name for GPT models.
    static func name(_ id: String, models: [CodexModelInfo]) -> String {
        if let parsed = claudeParsed(id) {
            return parsed.effortSuffix.map { "\(parsed.family) \(format(parsed.version)) (\($0))" }
                ?? "\(parsed.family) \(format(parsed.version))"
        }
        if let found = models.first(where: { $0.model == id }) {
            return prettyGPTName(found)
        }
        return prettyGPTID(id)
    }

    private struct ClaudeParsed {
        var family: String
        var version: Double
        var effortSuffix: String?
        var baseID: String
    }

    private static func claudeParsed(_ id: String) -> ClaudeParsed? {
        var parts = id.lowercased().split(separator: "-").map(String.init)
        guard parts.count >= 3, parts[0] == "claude" else { return nil }
        var effortSuffix: String?
        if let last = parts.last, effortSuffixes.contains(last) {
            effortSuffix = last
            parts.removeLast()
        }
        let baseID = parts.joined(separator: "-")
        // Old ids put the version first: claude-3-7-sonnet-…
        let familyIndex = Int(parts[1]) == nil ? 1 : parts.firstIndex { Int($0) == nil && $0 != "claude" } ?? 1
        guard familyIndex < parts.count else { return nil }
        let family = parts[familyIndex].capitalized
        let numbers = parts.filter { Int($0) != nil && $0.count < 8 }
        guard let major = numbers.first.flatMap(Double.init) else { return nil }
        let minor = numbers.count > 1 ? (Double(numbers[1]) ?? 0) : 0
        return ClaudeParsed(family: family, version: major + minor / 10, effortSuffix: effortSuffix, baseID: baseID)
    }

    /// "claude-opus-5-5" → ("Opus", 5.5); "claude-haiku-4-5-20251001" → ("Haiku", 4.5).
    static func claude(_ id: String) -> (String, Double)? {
        guard let parsed = claudeParsed(id) else { return nil }
        return (parsed.family, parsed.version)
    }

    /// "GPT-6.2-Sol" or "gpt-6.2-sol" → ("sol", 6.2).
    private static func gpt(_ name: String) -> (String, Double)? {
        let parts = name.lowercased().split(separator: "-")
        guard parts.count >= 2, parts[0] == "gpt", let version = Double(parts[1]) else { return nil }
        return (parts.dropFirst(2).joined(separator: "-"), version)
    }

    private static func prettyGPTName(_ model: CodexModelInfo) -> String {
        if model.displayName.lowercased() != model.model.lowercased() {
            return model.displayName
        }
        return prettyGPTID(model.displayName)
    }

    private static func prettyGPTID(_ raw: String) -> String {
        let lower = raw.lowercased()
        guard lower.hasPrefix("gpt-") else { return raw }
        let parts = lower.split(separator: "-").map(String.init)
        guard parts.count >= 2 else { return raw }
        let formatted = parts.enumerated().map { idx, part in
            if idx == 0 { return "GPT" }
            if Double(part) != nil { return part }
            return part.capitalized
        }
        return formatted.joined(separator: "-")
    }

    private static func gptFamilyOrder(_ family: String) -> Int {
        if let idx = coreGPTFamilies.firstIndex(of: family) { return idx }
        return family.isEmpty ? coreGPTFamilies.count : coreGPTFamilies.count + 1
    }

    private static func format(_ version: Double) -> String {
        version == version.rounded() ? String(Int(version)) : String(format: "%.1f", version)
    }

    private static func order(_ name: String) -> Int {
        ["Fable", "Opus", "Sonnet", "Haiku"].firstIndex { name.hasPrefix($0) } ?? 9
    }
}
