import SwiftUI

/// The accounts' usage from the Mac (Shelby, 2026-12-09, replacing the EasyCLIProxy rollover
/// screen): one compact section per agent — the account it's signed in to, then a slim bar per
/// limit with how much is left and when it resets. Switching accounts happens on the Mac.
struct MobileUsageView: View {
    @Environment(MobileStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var usage: Companion.Usage?
    @State private var problem: String?

    var body: some View {
        NavigationStack {
            List {
                if let problem { Section { Label(problem, systemImage: "wifi.exclamationmark").foregroundStyle(.orange) } }
                if let usage {
                    agent("Claude", icon: Backend.claude.iconName,
                          account: [usage.claudeAccount, usage.claudePlan].compactMap { $0 }.joined(separator: " \u{00B7} "),
                          usage.claude)
                    agent("Codex", icon: Backend.codex.iconName,
                          account: usage.codexSignedIn == false ? "ChatGPT \u{00B7} not signed in" : "ChatGPT", usage.codex)
                    agent("Gemini", icon: Backend.gemini.iconName,
                          account: usage.geminiAccount ?? "Google (Antigravity)", usage.gemini ?? [])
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

    private func agent(_ name: String, icon: String, account: String, _ windows: [Companion.Usage.Window]) -> some View {
        Section {
            if windows.isEmpty {
                Text("No limits yet. They show after \(name) answers on the Mac.").font(.footnote).foregroundStyle(.secondary)
            }
            ForEach(windows, id: \.self) { meter($0) }
        } header: {
            HStack(spacing: 6) {
                Image(icon).resizable().scaledToFit().frame(width: 14, height: 14)
                Text(name)
                Spacer(minLength: 6)
                Text(account).textCase(nil).lineLimit(1).truncationMode(.middle)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("usage-\(name.lowercased())")
        }
    }

    /// "5-hour ▓▓▓▓▓░░ 82% left · resets in 2h", then the pace when it's worth a line.
    private func meter(_ window: Companion.Usage.Window) -> some View {
        let used = min(1, max(0, window.fraction ?? 0))
        let left = 1 - used
        let tint: Color = left <= 0.1 ? .red : left <= 0.25 ? .orange : .accentColor
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Text(window.label).font(.subheadline)
                Spacer()
                Text(Self.leftLine(window)).font(.subheadline.monospacedDigit())
                    .foregroundStyle(left <= 0.25 ? tint : .secondary)
            }
            ProgressView(value: left).tint(tint)
            if let line = Self.burnLine(window), line.warn {
                Text(line.text).font(.caption).foregroundStyle(.orange)
                    .accessibilityIdentifier("usage-burn")
            }
        }
        .accessibilityElement(children: .combine)
    }

    /// "82% left · resets in 2h" ("resets Fri" past a day).
    static func leftLine(_ window: Companion.Usage.Window, now: Date = Date()) -> String {
        guard let used = window.fraction else { return "Unknown" }
        var text = "\(Int(((1 - min(1, max(0, used))) * 100).rounded()))% left"
        if let reset = window.resetsAt, reset > now {
            let seconds = reset.timeIntervalSince(now)
            text += " \u{00B7} resets " + (seconds < 3600 ? "in \(max(1, Int(seconds / 60)))m"
                : seconds < 86_400 ? "in \(Int((seconds / 3600).rounded()))h" : reset.formatted(.dateTime.weekday(.abbreviated)))
        }
        return text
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
        } catch {
            problem = error.localizedDescription
        }
    }
}
