import SwiftUI

/// A small ring under the message box showing how full the chat's context is. Hover for the
/// numbers, click for them plus the account's usage limits. Drawn statically: it only redraws
/// when the numbers change.
struct UsageMeter: View {
    /// Just the percentage, for the small floating chat.
    var compact = false
    let session: ChatSession
    let color: Color
    @State private var isOpen = false

    private var context: ContextUsage? { session.contextUsage[session.record.backend] }
    private var limits: [UsageWindow] { UsageLimits.shared.windows(for: session.record.backend) }

    var body: some View {
        if let context {
            let fraction = context.fraction
            Button { isOpen.toggle() } label: {
                HStack(spacing: 5) {
                    ZStack {
                        Circle().stroke(Color.secondary.opacity(0.25), lineWidth: 2)
                        Circle()
                            .trim(from: 0, to: max(0.02, fraction ?? 0))
                            .stroke(ringColor(fraction ?? 0), style: StrokeStyle(lineWidth: 2, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                    }
                    .frame(width: 12, height: 12)
                    Text(fraction.map { (compact ? "" : "Context ") + "\(Int(($0 * 100).rounded()))%" } ?? "\(Self.tokens(context.used))" + (compact ? "" : " tokens"))
                        .lineLimit(1)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(fraction.map { $0 >= 0.75 ? ringColor($0) : Color.secondary } ?? .secondary)
                }
                .padding(2)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(summary)
            .popover(isPresented: $isOpen, arrowEdge: .top) { details.padding(14).frame(width: 280) }
            // The limits live with the agents, in the background service: ask for the latest.
            .onChange(of: isOpen) { _, open in if open { Task { await Self.fetchFromService() } } }
            .accessibilityLabel(fraction.map { "Context \(Int($0 * 100)) percent full" } ?? "Context \(context.used) tokens")
        }
    }

    private func ringColor(_ fraction: Double) -> Color {
        fraction >= 0.9 ? .red : fraction >= 0.75 ? .orange : color
    }

    private var summary: String {
        var lines: [String] = []
        if let context { lines.append("Context: " + Self.contextText(context)) }
        for window in limits { lines.append("\(window.label) limit: " + Self.limitText(window)) }
        return lines.joined(separator: "\n")
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let context, let fraction = context.fraction {
                meterRow(title: "Context", value: Self.contextText(context), fraction: fraction,
                         tint: ringColor(fraction))
            }
            if !limits.isEmpty {
                Divider()
                Text("\(session.record.backend.label) usage limits").font(.callout.weight(.medium))
                ForEach(limits) { window in
                    meterRow(title: window.label, value: Self.limitText(window), fraction: window.utilization,
                             tint: window.utilization >= 0.9 ? .red : window.utilization >= 0.75 ? .orange : color)
                    if let burn = Self.burnText(window) {
                        Text(burn.text).font(.caption).foregroundStyle(burn.warn ? Color.orange : .secondary)
                    }
                }
            }
        }
    }

    private func meterRow(title: String, value: String, fraction: Double, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title).font(.callout)
                Spacer()
                Text(value).font(.caption).foregroundStyle(.secondary)
            }
            ProgressView(value: min(1, max(0, fraction))).tint(tint)
        }
    }

    static func contextText(_ context: ContextUsage) -> String {
        guard let window = context.window else { return "\(tokens(context.used)) tokens" }
        return "\(tokens(context.used)) of \(tokens(window)) tokens (\(Int(((context.fraction ?? 0) * 100).rounded()))%)"
    }

    static func limitText(_ window: UsageWindow) -> String {
        let used = "\(Int((window.utilization * 100).rounded()))% used"
        guard let reset = window.resetsAt else { return used }
        let when = Calendar.current.isDateInToday(reset)
            ? reset.formatted(date: .omitted, time: .shortened)
            : reset.formatted(.dateTime.weekday(.abbreviated).hour().minute())
        return "\(used), resets \(when)"
    }

    /// The Mac app asks the service for the limits (the agents run there).
    static func fetchFromService() async {
        guard RuntimeClient.usesDaemon,
              let reply = try? await RuntimeClient.shared.request("usage", timeout: .seconds(5)) else { return }
        let claude = (try? reply["claude"]?.decode([UsageWindow].self)) ?? []
        let codex = (try? reply["codex"]?.decode([UsageWindow].self)) ?? []
        let gemini = (try? reply["gemini"]?.decode([UsageWindow].self)) ?? []
        let claudeAccount = reply["claudeAccount"]?.string
        let claudePlan = reply["claudePlan"]?.string
        UsageLimits.shared.show(claude: claude, codex: codex, gemini: gemini,
                                claudeAccount: claudeAccount, claudePlan: claudePlan)
    }

    /// "Using 12% an hour · runs out around 3:40 PM, before it resets".
    static func burnText(_ window: UsageWindow) -> (text: String, warn: Bool)? {
        guard let burn = window.burn else { return nil }
        guard burn.perHour >= 0.005 else { return ("Barely used lately", false) }
        var text = "Using \(Int((burn.perHour * 100).rounded()))% an hour"
        if let run = burn.runsOutAt {
            let when = Calendar.current.isDateInToday(run) ? run.formatted(date: .omitted, time: .shortened)
                : run.formatted(.dateTime.weekday(.abbreviated).hour().minute())
            text += " \u{00B7} runs out around \(when)" + (burn.beforeReset ? ", before it resets" : "")
        }
        return (text, burn.beforeReset)
    }

    static func tokens(_ count: Int) -> String {
        switch count {
        case 1_000_000...: return String(format: count % 1_000_000 == 0 ? "%.0fM" : "%.1fM", Double(count) / 1_000_000)
        case 1_000...: return String(format: count >= 100_000 || count % 1_000 == 0 ? "%.0fK" : "%.1fK", Double(count) / 1_000)
        default: return "\(count)"
        }
    }
}

/// Gemini-only meter in the Mac composer showing how much of the 24 MB inline media budget
/// this Gemini session has used, with a one-click Fork action in the popover once it fills up.
struct GeminiMediaMeter: View {
    var compact = false
    let session: ChatSession
    let color: Color
    let canFork: Bool
    let onFork: () -> Void
    @State private var isOpen = false

    private var media: GeminiMediaBudget? { session.geminiMediaBudget }

    var body: some View {
        if let media {
            let tint = ringColor(media)
            Button { isOpen.toggle() } label: {
                HStack(spacing: 5) {
                    ZStack {
                        Circle().stroke(Color.secondary.opacity(0.25), lineWidth: 2)
                        Circle()
                            .trim(from: 0, to: max(0.02, media.fraction))
                            .stroke(tint, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                    }
                    .frame(width: 12, height: 12)
                    Image(systemName: media.isFull ? "photo.badge.exclamationmark" : "photo")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(media.isFull || media.isWarning ? tint : .secondary)
                    Text(compact ? "\(min(100, media.percent))%" : "Media \(media.label)")
                        .lineLimit(1)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(media.isFull || media.isWarning ? tint : .secondary)
                }
                .padding(2)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(tooltip(media))
            .popover(isPresented: $isOpen, arrowEdge: .top) {
                popoverBody(media).padding(14).frame(width: 280)
            }
            .accessibilityLabel("Gemini media \(media.label)")
            .accessibilityIdentifier("gemini-media-meter")
        }
    }

    private func ringColor(_ media: GeminiMediaBudget) -> Color {
        media.isFull ? .red : media.isWarning ? .orange : color
    }

    private func tooltip(_ media: GeminiMediaBudget) -> String {
        media.isFull
            ? "Gemini inline media limit reached (\(media.label)). Click to clear media and continue in a fresh Gemini session."
            : "Gemini inline media used: \(media.label) (24 MB per session)"
    }

    private func popoverBody(_ media: GeminiMediaBudget) -> some View {
        let tint = ringColor(media)
        let canClear = !session.isRunning && (media.bytes > 0 || media.isFull)
        return VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Label("Gemini media", systemImage: media.isFull ? "photo.badge.exclamationmark" : "photo")
                        .font(.callout.weight(.medium))
                    Spacer()
                    Text(media.label)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(media.isFull ? Color.red : .secondary)
                }
                ProgressView(value: media.fraction).tint(tint)
            }
            Text(media.isFull
                 ? "This Gemini session has hit its 24 MB inline media limit. Clear media to continue right here at 0 / 24 MB while keeping your conversation history."
                 : "Gemini allows up to 24 MB of cumulative inline images per session. Clear media anytime to reset to 0 / 24 MB while keeping your history.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if session.isRunning {
                Text("Wait for the current reply to finish to clear media or fork.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                VStack(spacing: 6) {
                    if media.isFull {
                        Button {
                            isOpen = false
                            session.clearGeminiMedia()
                        } label: {
                            Label("Clear Media", systemImage: "eraser")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.red)
                        .controlSize(.small)
                        .accessibilityIdentifier("gemini-media-popover-clear")
                    } else {
                        Button {
                            isOpen = false
                            session.clearGeminiMedia()
                        } label: {
                            Label("Clear Media", systemImage: "eraser")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(!canClear)
                        .accessibilityIdentifier("gemini-media-popover-clear")
                    }
                    if canFork {
                        Button {
                            isOpen = false
                            onFork()
                        } label: {
                            Label("Fork Session", systemImage: "arrow.triangle.branch")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .accessibilityIdentifier("gemini-media-popover-fork")
                    }
                }
            }
        }
    }
}
