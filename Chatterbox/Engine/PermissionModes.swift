import Foundation

/// How much an agent may do without asking. Each agent has its own set, matching the
/// choices in Claude Code and the Codex app.
struct PermissionMode: Identifiable, Hashable {
    var id: String
    var title: String
    var detail: String
    var systemImage: String
    /// Shown in orange: the agent can do anything without asking.
    var isUnrestricted = false
    var isRecommended = false
}

enum PermissionModes {
    static let claude: [PermissionMode] = [
        PermissionMode(id: "auto", title: "Auto", detail: "Claude handles permission decisions", systemImage: "wand.and.stars", isRecommended: true),
        PermissionMode(id: "default", title: "Manual", detail: "Always ask before making changes", systemImage: "hand.raised"),
        PermissionMode(id: "acceptEdits", title: "Accept edits", detail: "Automatically accept all file edits", systemImage: "pencil"),
        PermissionMode(id: "plan", title: "Plan", detail: "Create a plan before making changes", systemImage: "list.bullet.clipboard"),
        PermissionMode(id: "bypassPermissions", title: "Bypass permissions", detail: "Accepts all permissions", systemImage: "exclamationmark.shield", isUnrestricted: true),
    ]

    static let codex: [PermissionMode] = [
        PermissionMode(id: "readOnly", title: "Read only", detail: "Can look at files but not change them", systemImage: "eye"),
        PermissionMode(id: "ask", title: "Ask for approval", detail: "Always ask to edit external files and use the internet", systemImage: "hand.raised"),
        PermissionMode(id: "autoReview", title: "Approve for me", detail: "Only ask for actions detected as potentially unsafe", systemImage: "checkmark.shield"),
        PermissionMode(id: "fullAccess", title: "Full access", detail: "Unrestricted access to the internet and any file on your computer", systemImage: "exclamationmark.shield", isUnrestricted: true),
    ]

    /// agy's own modes (`session/set_mode`), plus Bypass: Chatterbox approves each request
    /// itself (agy's own bypass is only a launch flag).
    static let gemini: [PermissionMode] = [
        PermissionMode(id: "auto", title: "Auto", detail: "Approves edits and safe commands; asks before anything irreversible", systemImage: "wand.and.stars", isRecommended: true),
        PermissionMode(id: "default", title: "Manual", detail: "Asks before edits and commands", systemImage: "hand.raised"),
        PermissionMode(id: "accept-edits", title: "Accept edits", detail: "Approves file edits in the workspace without asking", systemImage: "pencil"),
        PermissionMode(id: "plan", title: "Plan", detail: "Plans carefully before making changes", systemImage: "list.bullet.clipboard"),
        PermissionMode(id: "bypass", title: "Bypass permissions", detail: "Accepts all permissions", systemImage: "exclamationmark.shield", isUnrestricted: true),
    ]

    static func modes(for backend: Backend) -> [PermissionMode] {
        switch backend {
        case .claude: claude
        case .codex: codex
        case .gemini: gemini
        }
    }

    static func mode(_ id: String, for backend: Backend) -> PermissionMode {
        let all = modes(for: backend)
        return all.first { $0.id == id } ?? all[1] // Manual / Ask for approval
    }

    /// Sidechat planning mode (displayed across Mac and iPhone/Duo): full research, network,
    /// mockups, and Sidechat-folder writes are allowed while project files stay protected.
    static let sidechatModeID = "planning"
    static let sidechatTitle = "Planning"
    static let sidechatSystemImage = "list.bullet.clipboard"
    static let sidechatDetail = "Planning Sidechat — can research, browse, inspect code, build mockups in its own folder, and send plans upstream. Project files can't be edited."

    static var sidechatPermission: PermissionMode {
        PermissionMode(id: sidechatModeID, title: sidechatTitle, detail: sidechatDetail, systemImage: sidechatSystemImage)
    }

    /// Underlying backend mode for a Planning Sidechat:
    /// - Claude & Gemini use `"default"` so Chatterbox's permission hooks hard-block project edits
    ///   while auto-allowing research, browser, MCPs, and Sidechat-folder writes.
    /// - Codex uses `"workspace-write"` scoped to the Sidechat folder with `networkAccess: true`
    ///   (falling back to `"readOnly"` on remote PCs without a local Sidechat folder).
    static func readOnlyMode(for backend: Backend) -> String {
        switch backend {
        case .claude: "default"
        case .codex: "readOnly"
        case .gemini: "default"
        }
    }

    static func readOnlyPermission(for backend: Backend) -> PermissionMode {
        sidechatPermission
    }

    /// Only for Studio creation (including New Chat reusing an empty slot) and work threads.
    /// Initialize all agents so switching or applying presets keeps bypass permissions.
    static func applyNewStudioDefaults(to record: inout ConversationRecord, folder: String) {
        let backend = record.backend
        record.claudeMode = "bypassPermissions"
        record.claudeCanEdit = true
        if record.codex == nil {
            let defaults = AppPreferences.defaults
            record.codex = CodexSettings(folder: folder, canEdit: true, mode: "fullAccess")
            record.codex?.model = defaults.string(forKey: "codexDefaultModel").flatMap { $0.isEmpty ? nil : $0 }
            record.codex?.effort = defaults.string(forKey: "codexDefaultEffort").flatMap { $0.isEmpty ? nil : $0 }
        } else {
            record.codex?.canEdit = true
            record.codex?.mode = "fullAccess"
        }
        if record.gemini == nil { record.gemini = GeminiSettings() }
        record.gemini?.mode = "bypass"
        // Adding Codex settings must not implicitly switch a Claude chat to Codex.
        record.activeBackend = backend
    }

    /// Defaults for new chats, from Settings: unrestricted unless you choose otherwise.
    static var defaultClaude: String {
        AppPreferences.defaults.string(forKey: "claudeDefaultMode") ?? "bypassPermissions"
    }

    static var defaultGemini: String {
        AppPreferences.defaults.string(forKey: "geminiDefaultMode") ?? "bypass"
    }

    static var defaultCodex: String {
        AppPreferences.defaults.string(forKey: "codexDefaultMode") ?? "fullAccess"
    }
}
