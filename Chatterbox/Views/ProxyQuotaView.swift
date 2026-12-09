import SwiftUI

struct ProxyQuotaView: View {
    var route: String? = nil
    var store = ProxyQuotaStore.shared
    var compact = false
    @AppStorage(EasyCLIProxy.enabledKey) private var proxyEnabledPref = false
    @AppStorage(EasyCLIProxy.claudeKey) private var proxyClaudePref = false
    @AppStorage(EasyCLIProxy.codexKey) private var proxyCodexPref = false

    private var proxyEnabled: Bool {
        if let explicit = AppPreferences.defaults.object(forKey: EasyCLIProxy.enabledKey) as? Bool { return explicit }
        return proxyEnabledPref || proxyClaudePref || proxyCodexPref
    }
    private var primaryClaudeEmail: String? {
        ClaudeModels.shared.accountEmail ?? UsageLimits.shared.claudeAccount
    }
    private var primaryClaudePlan: String? {
        ClaudeModels.shared.plan ?? UsageLimits.shared.claudePlan
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Account Usage").font(.title2.bold())
                    Text(subtitle).font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                if store.refreshing || ClaudeModels.shared.refreshingAccount {
                    ProgressView().controlSize(.small).accessibilityLabel("Refreshing account usage")
                }
                Button {
                    Task {
                        async let service: Void = UsageMeter.fetchFromService()
                        async let account: Bool = ClaudeModels.shared.refreshAccount(force: true)
                        if proxyEnabled { await store.refresh() }
                        _ = await (service, account)
                    }
                } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                    .disabled(store.refreshing)
            }
            if let route {
                Label(route, systemImage: "arrow.triangle.branch").font(.callout)
                if proxyEnabled {
                    Text("Configured route; the active process and account can differ until the next launch. Rollover cards show the EasyCLIProxy pool.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            directClaudeSection
            directCodexSection
            if proxyEnabled {
                if let problem = store.problem {
                    Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                    if !store.accounts.isEmpty { Text("Showing the previous results.").font(.caption).foregroundStyle(.secondary) }
                }
                if store.accounts.isEmpty && !store.refreshing && store.problem == nil {
                    ContentUnavailableView("No Claude, Codex or Gemini accounts in EasyCLIProxy", systemImage: "person.crop.circle.badge.questionmark", description: Text("Add accounts in EasyCLIProxyAPI, then refresh."))
                }
                forProvider("claude", title: "Claude Rollover Pool")
                forProvider("codex", title: "Codex Rollover Pool")
                forProvider("antigravity", title: "Gemini Rollover Pool")
            }
            geminiSection
            if proxyEnabled, let date = store.lastRefresh {
                Text("Proxy quota refreshed \(date.formatted(date: .omitted, time: .shortened))").font(.caption).foregroundStyle(.secondary)
            }
            Text(proxyEnabled
                 ? "Switch your primary Claude account in Settings → Claude Code & Codex, or manage rollover accounts in EasyCLIProxyAPI."
                 : "Direct mode: showing your primary accounts. Enable EasyCLIProxy in Settings → Proxy for multi-account rollover.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .task {
            async let service: Void = UsageMeter.fetchFromService()
            async let account: Bool = ClaudeModels.shared.refreshAccount()
            if proxyEnabled { await store.refreshIfNeeded() }
            _ = await (service, account)
        }
    }

    private var subtitle: String {
        if proxyEnabled {
            return UsageLimits.shared.gemini.isEmpty
                ? "Primary accounts + EasyCLIProxy rollover"
                : "Primary accounts, EasyCLIProxy rollover, and Gemini"
        }
        return UsageLimits.shared.gemini.isEmpty
            ? "Primary direct accounts"
            : "Primary direct accounts and Gemini (Antigravity)"
    }

    /// Direct Claude Code account and live limits from Claude Code's own rate-limit headers.
    @ViewBuilder private var directClaudeSection: some View {
        let windows = UsageLimits.shared.claude
        if primaryClaudeEmail != nil || !windows.isEmpty {
            let name = primaryClaudeEmail ?? "Claude Code (Direct)"
            let detail = [primaryClaudePlan, EasyCLIProxy.shared.claudeOn ? "Rollover on" : "Direct"].compactMap { $0 }.joined(separator: " \u{00B7} ")
            let account = ProxyQuotaAccount(
                id: "direct-claude", provider: "claude", name: name, disabled: false,
                windows: windows.map {
                    ProxyQuotaWindow(title: $0.label == "Weekly" ? "Weekly limit" : "\($0.label) window",
                                     remaining: max(0, min(100, (1 - $0.utilization) * 100)), reset: $0.resetsAt)
                },
                problem: windows.isEmpty ? "Limits appear after your next Claude reply." : nil
            )
            HStack {
                Text("Claude").font(.headline)
                if !detail.isEmpty { Text(detail).font(.caption).foregroundStyle(.secondary) }
            }
            card(account, badge: "Primary")
        }
    }

    /// Direct Codex limits when reported.
    @ViewBuilder private var directCodexSection: some View {
        let windows = UsageLimits.shared.codex
        if !windows.isEmpty {
            let account = ProxyQuotaAccount(
                id: "direct-codex", provider: "codex", name: "Codex (ChatGPT)", disabled: false,
                windows: windows.map {
                    ProxyQuotaWindow(title: $0.label == "Weekly" ? "Weekly limit" : "\($0.label) window",
                                     remaining: max(0, min(100, (1 - $0.utilization) * 100)), reset: $0.resetsAt)
                }
            )
            HStack {
                Text("Codex").font(.headline)
                Text(EasyCLIProxy.shared.codexOn ? "Rollover on" : "Direct").font(.caption).foregroundStyle(.secondary)
            }
            card(account, badge: "Primary")
        }
    }

    /// Gemini isn't in the proxy: its limits come from Antigravity's own `/usage` (GeminiUsage),
    /// the same numbers as the usage meter in Gemini chats.
    @ViewBuilder private var geminiSection: some View {
        let windows = UsageLimits.shared.gemini
        if !windows.isEmpty {
            let account = ProxyQuotaAccount(id: "gemini", provider: "gemini", name: "Google account (Antigravity)", disabled: false,
                                            windows: windows.map { ProxyQuotaWindow(title: $0.label == "Weekly" ? "Weekly limit" : "\($0.label) window",
                                                                                     remaining: (1 - $0.utilization) * 100, reset: $0.resetsAt) })
            HStack { Text("Gemini").font(.headline); Text("1 account").font(.caption).foregroundStyle(.secondary) }
            card(account, badge: nil)
        }
    }

    @ViewBuilder private func forProvider(_ provider: String, title: String) -> some View {
        let raw = store.accounts.filter { $0.provider == provider }
        let accounts = raw.sorted { a, b in
            let aPrimary = provider == "claude" && primaryClaudeEmail.map { a.name.caseInsensitiveCompare($0) == .orderedSame } == true
            let bPrimary = provider == "claude" && primaryClaudeEmail.map { b.name.caseInsensitiveCompare($0) == .orderedSame } == true
            if aPrimary != bPrimary { return aPrimary }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
        if !accounts.isEmpty {
            HStack { Text(title).font(.headline); Text("\(accounts.count) \(accounts.count == 1 ? "account" : "accounts")").font(.caption).foregroundStyle(.secondary) }
            VStack(alignment: .leading, spacing: 12) {
                ForEach(accounts) { account in
                    let isPrimary = provider == "claude" && primaryClaudeEmail.map { account.name.caseInsensitiveCompare($0) == .orderedSame } == true
                    card(account, badge: isPrimary ? "Primary" : "Rollover")
                }
            }
        }
    }

    private func card(_ account: ProxyQuotaAccount, badge: String?) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(account.name).font(.subheadline.weight(.semibold)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                if let badge {
                    Text(badge)
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(badge == "Primary" ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.08), in: Capsule())
                        .foregroundStyle(badge == "Primary" ? Color.accentColor : .secondary)
                }
            }
            Label(account.status, systemImage: account.status == "Available" ? "checkmark.circle" : account.status == "Limited" ? "clock" : "info.circle")
                .font(.caption).foregroundStyle(account.status == "Limited" ? .orange : .secondary)
            if let problem = account.problem { Text(problem).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            if account.windows.isEmpty && account.problem == nil { Text(store.refreshing ? "Checking quota…" : "No quota windows reported.").font(.caption).foregroundStyle(.secondary) }
            ViewThatFits(in: .horizontal) {
                windowGrid(account.windows, columns: account.windows.count > 1 ? 2 : 1)
                    .frame(minWidth: account.windows.count > 1 ? 456 : 0)
                windowGrid(account.windows, columns: 1)
            }
        }
        .padding(14).frame(maxWidth: .infinity, alignment: .topLeading)
        .background(.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.primary.opacity(0.1)))
    }

    private func windowGrid(_ windows: [ProxyQuotaWindow], columns: Int) -> some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 16, alignment: .top), count: columns), alignment: .leading, spacing: 12) {
            ForEach(windows) { window in
                VStack(alignment: .leading, spacing: 5) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(window.title).font(.caption).fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 6)
                        Text(window.remaining.map { "\(Int($0.rounded()))% remaining" } ?? "Unknown").font(.caption.weight(.semibold)).monospacedDigit()
                    }
                    if let remaining = window.remaining {
                        GeometryReader { geometry in
                            ZStack(alignment: .leading) {
                                Capsule().fill(.primary.opacity(0.12))
                                Capsule().fill(remaining <= 10 ? Color.orange : Color.accentColor)
                                    .frame(width: geometry.size.width * remaining / 100)
                            }
                        }
                        .frame(height: 6)
                        .accessibilityElement().accessibilityLabel(window.title).accessibilityValue("\(Int(remaining)) percent remaining")
                    }
                    if let reset = window.reset {
                        Text("Resets \(reset.formatted(date: .abbreviated, time: .shortened))").font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }
}

struct ProxyQuotaToolbarButton: View {
    let bridge: ChatToolbarBridge
    @State private var showing = false
    private var route: String? {
        guard let session = bridge.session else { return nil }
        if session.record.backend == .claude {
            let who = ClaudeModels.shared.accountEmail ?? UsageLimits.shared.claudeAccount
            let acct = who.map { " (\($0))" } ?? ""
            return EasyCLIProxy.shared.claudeOn
                ? "Claude · EasyCLIProxy rollover enabled (direct fallback if unavailable)"
                : "Claude · Direct\(acct)"
        }
        if !EasyCLIProxy.shared.isEnabled { return "Codex · Direct (ChatGPT)" }
        if session.codexRoute == .direct { return "Codex · Direct requested" }
        if session.codexRoute == .proxy || EasyCLIProxy.shared.codexOn { return "Codex · Proxy requested" }
        let provider = EasyCLIProxy.directCodexProvider
        return provider == "openai" ? "Codex · Direct connection" : "Codex · Global provider: \(provider)"
    }
    var body: some View {
        Button { showing.toggle() } label: { Image(systemName: "chart.bar.xaxis") }
            .help("Account usage and connection route").accessibilityLabel("Account Usage")
            .popover(isPresented: $showing) {
                ScrollView { ProxyQuotaView(route: route, compact: true).padding(20) }
                    .frame(width: 580, height: 580)
            }
    }
}
