import SwiftUI

/// Account Usage (Shelby, 2026-12-09, replacing the EasyCLIProxy rollover view): one compact
/// block per agent — Claude, Codex, Gemini — with the account it's signed in to, a slim bar per
/// limit ("% left · resets in 3h"), and a Switch button where Chatterbox can switch the account.
/// In Settings → Usage and the toolbar's usage popover.
struct AccountUsageView: View {
    @Environment(AppModel.self) private var model
    var compact = false
    @State private var refreshing = false
    @State private var switchingGemini = false
    @State private var geminiNote: String?
    @State private var geminiSwitch: Task<Void, Never>?
    @State private var geminiEmail: String?

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 14 : 18) {
            HStack(alignment: .firstTextBaseline) {
                Text("Usage").font(compact ? .headline : .title2.bold())
                Spacer()
                if refreshing { ProgressView().controlSize(.small) }
                Button { Task { await refresh(force: true) } } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.borderless)
                    .help("Refresh usage")
                    .accessibilityLabel("Refresh usage")
                    .disabled(refreshing)
            }
            AgentUsageBlock(
                icon: Backend.claude.iconName, name: "Claude",
                account: [ClaudeModels.shared.accountEmail ?? UsageLimits.shared.claudeAccount,
                          ClaudeModels.shared.plan ?? UsageLimits.shared.claudePlan].compactMap { $0 }.joined(separator: " · "),
                windows: UsageLimits.shared.claude,
                empty: "Limits appear after your next Claude reply.",
                switchTitle: ClaudeModels.shared.switchingAccount ? "Signing in…" : "Switch…",
                switching: ClaudeModels.shared.switchingAccount
            ) {
                Task { if await ClaudeModels.shared.switchAccount() { await AccountSwitching.claudeChanged(model) } }
            }
            AgentUsageBlock(
                icon: Backend.codex.iconName, name: "Codex",
                account: "ChatGPT" + (ChatSession.codexHasChatGPTSignIn ? "" : " · not signed in (run codex login)"),
                windows: UsageLimits.shared.codex,
                empty: "Limits appear after your next Codex reply."
            )
            AgentUsageBlock(
                icon: Backend.gemini.iconName, name: "Gemini",
                account: geminiEmail ?? "Google (Antigravity)",
                windows: UsageLimits.shared.gemini,
                empty: GeminiACPProcess.locateBinary() == nil ? "Install Antigravity CLI (agy) to use Gemini." : "Limits appear after your next Gemini reply.",
                switchTitle: GeminiACPProcess.locateBinary() == nil ? nil : (switchingGemini ? "Cancel" : "Switch…"),
                note: geminiNote
            ) {
                if switchingGemini { geminiSwitch?.cancel(); return }
                guard let agy = GeminiACPProcess.locateBinary() else { return }
                switchingGemini = true
                geminiNote = "Terminal opened: choose Log in with Google, open the link, and paste the code Google gives you there."
                geminiSwitch = Task {
                    let outcome = await GeminiAccount.switchAccount(agy: agy)
                    switchingGemini = false
                    switch outcome {
                    case .switched: geminiNote = "Switched. Gemini chats use it from their next message; you can close Terminal."
                        GeminiUsage.shared.refresh()
                        geminiEmail = await Task.detached { GeminiSignIn.email }.value
                    case .kept(let why), .failed(let why): geminiNote = why
                    }
                }
            }
        }
        .task { await refresh(force: false) }
        .accessibilityIdentifier("account-usage")
    }

    private func refresh(force: Bool) async {
        refreshing = true
        async let service: Void = UsageMeter.fetchFromService()
        async let account: Bool = ClaudeModels.shared.refreshAccount(force: force)
        async let gemini: String? = Task.detached(priority: .utility) { GeminiSignIn.email }.value
        _ = await (service, account)
        geminiEmail = await gemini
        refreshing = false
    }
}

/// One agent: its logo and name, the account on the right, then a bar per limit.
struct AgentUsageBlock: View {
    let icon: String
    let name: String
    let account: String
    let windows: [UsageWindow]
    let empty: String
    var switchTitle: String? = nil
    var switching = false
    var note: String? = nil
    var onSwitch: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(icon).resizable().scaledToFit().frame(width: 16, height: 16)
                Text(name).font(.subheadline.weight(.semibold))
                Text(account).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 6)
                if let switchTitle {
                    Button(switchTitle, action: onSwitch)
                        .controlSize(.small)
                        .disabled(switching)
                        .accessibilityIdentifier("usage-switch-\(name.lowercased())")
                }
            }
            if windows.isEmpty {
                Text(empty).font(.caption).foregroundStyle(.secondary)
            } else {
                // A grid, so every bar starts and ends at the same place whatever its text.
                Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 7) {
                    ForEach(windows) { window in
                        GridRow {
                            Text(window.label).font(.caption)
                            UsageBar(window: window)
                            Text(UsageBar.detail(window)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                .lineLimit(1).frame(minWidth: 140, alignment: .trailing).gridColumnAlignment(.trailing)
                        }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(window.label)
                        .accessibilityValue(UsageBar.detail(window))
                    }
                }
            }
            if let note { Text(note).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("usage-\(name.lowercased())")
    }
}

/// One limit's bar: how much is left, orange near the end. Its label and detail sit beside it
/// in the block's grid.
struct UsageBar: View {
    let window: UsageWindow
    private var left: Double { max(0, min(1, 1 - window.utilization)) }

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.12))
                Capsule().fill(left <= 0.1 ? Color.orange : Color.accentColor)
                    .frame(width: max(left > 0 ? 3 : 0, geometry.size.width * left))
            }
        }
        .frame(minWidth: 60, maxWidth: .infinity)
        .frame(height: 5)
    }

    /// "82% left · resets in 2h"; "resets Fri" past a day; a warning when it runs out first.
    static func detail(_ window: UsageWindow, now: Date = Date()) -> String {
        let percent = "\(Int((max(0, min(1, 1 - window.utilization)) * 100).rounded()))% left"
        if window.burn?.beforeReset == true, let out = window.burn?.runsOutAt { return percent + " · runs out " + relative(out, now: now) }
        guard let reset = window.resetsAt else { return percent }
        return percent + " · resets " + relative(reset, now: now)
    }

    static func relative(_ date: Date, now: Date) -> String {
        let seconds = date.timeIntervalSince(now)
        if seconds <= 60 { return "now" }
        if seconds < 3600 { return "in \(Int(seconds / 60))m" }
        if seconds < 86_400 { return "in \(Int((seconds / 3600).rounded()))h" }
        return date.formatted(.dateTime.weekday(.abbreviated))
    }
}

/// After the Claude account changes: clear stale numbers and restart idle Claude processes so
/// they pick up the new sign-in (the service does it when it's running the chats).
enum AccountSwitching {
    @MainActor static func claudeChanged(_ model: AppModel) async {
        UsageLimits.shared.clearClaude()
        if RuntimeClient.usesDaemon {
            _ = try? await RuntimeClient.shared.request("restartClaudeAccount", timeout: .seconds(15))
            await UsageMeter.fetchFromService()
        } else {
            for session in model.sessions where session.record.backend == .claude {
                session.restartClaudeForNewTools()
            }
        }
    }
}

/// The toolbar's usage button: the same view in a popover.
struct AccountUsageToolbarButton: View {
    @State private var showing = false
    var body: some View {
        Button { showing.toggle() } label: { Image(systemName: "chart.bar.xaxis") }
            .help("Account usage").accessibilityLabel("Account Usage")
            .popover(isPresented: $showing) {
                AccountUsageView(compact: true).padding(16).frame(width: 420)
            }
    }
}
