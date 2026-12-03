import SwiftUI

/// The accounts' usage from the Mac: Claude's and Codex's limit windows (how much is used,
/// and when each resets), and each EasyCLIProxy account's remaining quota.
struct MobileUsageView: View {
    @Environment(MobileStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var usage: Companion.Usage?
    @State private var problem: String?
    @State private var updatingProxy = false

    var body: some View {
        NavigationStack {
            List {
                if let problem { Section { Label(problem, systemImage: "wifi.exclamationmark").foregroundStyle(.orange) } }
                if let usage {
                    claudeSection(usage)
                    limits("Codex", usage.codex)
                    if let gemini = usage.gemini, !gemini.isEmpty { limits("Gemini", gemini) }
                    if usage.proxyEnabled != false, let accounts = usage.proxyAccounts {
                        Section {
                            if let note = usage.proxyProblem { Text(note).font(.footnote).foregroundStyle(.orange) }
                            if accounts.isEmpty { Text("No accounts yet").foregroundStyle(.secondary) }
                            ForEach(accounts, id: \.self) { account in
                                VStack(alignment: .leading, spacing: 8) {
                                    HStack(spacing: 6) {
                                        Text(account.name).font(.subheadline.weight(.semibold)).lineLimit(1)
                                        Text(account.isPrimary == true ? "Primary" : "Rollover")
                                            .font(.caption2.weight(.semibold))
                                            .padding(.horizontal, 6).padding(.vertical, 2)
                                            .background(account.isPrimary == true ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.08), in: Capsule())
                                            .foregroundStyle(account.isPrimary == true ? Color.accentColor : .secondary)
                                        Spacer()
                                        Text(account.status).font(.caption).foregroundStyle(account.status == "Available" ? Color.secondary : Color.orange)
                                    }
                                    ForEach(account.windows, id: \.self) { window in meter(window, remaining: true) }
                                    if let note = account.problem { Text(note).font(.caption).foregroundStyle(.secondary) }
                                }
                                .padding(.vertical, 4)
                            }
                        } header: { Text("EasyCLIProxy rollover pool") } footer: {
                            if let checked = usage.proxyChecked { Text("Checked \(checked.formatted(.relative(presentation: .named)))") }
                        }
                    }
                    if let proxyEnabled = usage.proxyEnabled {
                        Section {
                            Toggle("Enable EasyCLIProxy", isOn: Binding(
                                get: { proxyEnabled },
                                set: { next in updateProxy(enabled: next, claude: next ? (usage.proxyClaude ?? true) : nil, codex: nil) }
                            ))
                            .disabled(updatingProxy)
                            if proxyEnabled {
                                Toggle("Send Claude through proxy", isOn: Binding(
                                    get: { usage.proxyClaude ?? false },
                                    set: { next in updateProxy(enabled: true, claude: next, codex: nil) }
                                ))
                                .disabled(updatingProxy)
                                Toggle("Send Codex through proxy", isOn: Binding(
                                    get: { usage.proxyCodex ?? false },
                                    set: { next in updateProxy(enabled: true, claude: nil, codex: next) }
                                ))
                                .disabled(updatingProxy)
                            }
                        } header: { Text("Multi-account rollover") } footer: {
                            Text(proxyEnabled
                                 ? "Pools multiple subscriptions through EasyCLIProxyAPI on your Mac. Turn off to connect directly using your primary account only."
                                 : "Direct mode: using your primary signed-in accounts only. Turn on EasyCLIProxy if you want multi-account rollover.")
                        }
                    }
                } else if problem == nil {
                    ProgressView().frame(maxWidth: .infinity)
                }
            }
            .navigationTitle("Usage").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .refreshable { await load(refresh: true) }
            .task { await load(refresh: false) }
        }
    }

    @ViewBuilder
    private func claudeSection(_ usage: Companion.Usage) -> some View {
        Section("Claude") {
            if let email = usage.claudeAccount, !email.isEmpty {
                HStack(spacing: 6) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(email).font(.subheadline.weight(.semibold)).lineLimit(1)
                        let detail = [usage.claudePlan, usage.proxyClaude == true ? "Proxy rollover" : "Direct"].compactMap { $0 }.joined(separator: " \u{00B7} ")
                        if !detail.isEmpty {
                            Text(detail).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Text("Primary")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .background(Color.accentColor.opacity(0.16), in: Capsule())
                        .foregroundStyle(Color.accentColor)
                }
            }
            if usage.claude.isEmpty {
                Text("No limits reported yet. They show after Claude answers on the Mac.").font(.footnote).foregroundStyle(.secondary)
            }
            ForEach(usage.claude, id: \.self) { meter($0, remaining: false) }
        }
    }

    private func updateProxy(enabled: Bool, claude: Bool?, codex: Bool?) {
        guard !updatingProxy else { return }
        updatingProxy = true
        Task {
            defer { updatingProxy = false }
            do {
                usage = try await store.setProxySettings(enabled: enabled, claude: claude, codex: codex)
                problem = nil
            } catch {
                problem = error.localizedDescription
            }
        }
    }

    @ViewBuilder
    private func limits(_ agent: String, _ windows: [Companion.Usage.Window]) -> some View {
        Section(agent) {
            if windows.isEmpty {
                Text("No limits reported yet. They show after \(agent) answers on the Mac.").font(.footnote).foregroundStyle(.secondary)
            }
            ForEach(windows, id: \.self) { meter($0, remaining: false) }
        }
    }

    /// A labelled bar: how much of a limit is used, or how much of a quota is left.
    private func meter(_ window: Companion.Usage.Window, remaining: Bool) -> some View {
        let fraction = min(1, max(0, window.fraction ?? 0))
        let used = remaining ? 1 - fraction : fraction
        let tint: Color = used >= 0.9 ? .red : used >= 0.75 ? .orange : .accentColor
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(window.label).font(.subheadline)
                Spacer()
                Text(window.fraction == nil ? "Unknown" : "\(Int((fraction * 100).rounded()))% \(remaining ? "left" : "used")")
                    .font(.subheadline.monospacedDigit()).foregroundStyle(used >= 0.75 ? tint : .secondary)
            }
            ProgressView(value: used).tint(tint)
            if let reset = window.resetsAt, reset > Date() {
                Text("Resets \(reset.formatted(.relative(presentation: .named)))").font(.caption).foregroundStyle(.secondary)
            }
            if !remaining, let line = Self.burnLine(window) {
                Text(line.text).font(.caption).foregroundStyle(line.warn ? Color.orange : .secondary)
                    .accessibilityIdentifier("usage-burn")
            }
        }
        .accessibilityElement(children: .combine)
    }

    /// "Using 12% an hour · runs out around 3:40 PM, before it resets": the pace lately.
    static func burnLine(_ window: Companion.Usage.Window) -> (text: String, warn: Bool)? {
        guard let rate = window.perHour else { return nil }
        guard rate >= 0.005 else { return ("Barely used lately", false) }
        var text = "Using \(Int((rate * 100).rounded()))% an hour"
        if let run = window.runsOutAt {
            let when = Calendar.current.isDateInToday(run) ? run.formatted(date: .omitted, time: .shortened)
                : run.formatted(.dateTime.weekday(.abbreviated).hour().minute())
            text += " \u{00B7} runs out around \(when)" + (window.runsOutBeforeReset == true ? ", before it resets" : "")
        }
        return (text, window.runsOutBeforeReset == true)
    }

    private func load(refresh: Bool) async {
        do {
            usage = try await store.usage(refresh: refresh)
            problem = nil
            // A refreshed proxy check lands a moment later.
            if refresh {
                try? await Task.sleep(for: .seconds(3))
                usage = try await store.usage()
            }
        } catch {
            problem = error.localizedDescription
        }
    }
}
