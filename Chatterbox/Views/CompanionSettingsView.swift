import SwiftUI

/// Settings > iPhone: turn on the Chatterbox iPhone app, pair a phone, and see paired phones.
struct CompanionSettingsView: View {
    @AppStorage(CompanionServer.enabledKey) private var enabled = false
    private var server: CompanionServer { .shared }

    var body: some View {
        Form {
            Section {
                Toggle("Let the Chatterbox iPhone app connect", isOn: $enabled)
                    .onChange(of: enabled) { _, on in server.setEnabled(on) }
                if enabled {
                    LabeledContent("Status") {
                        if let problem = server.problem {
                            Text(problem).foregroundStyle(.orange)
                        } else {
                            Text(server.isRunning ? "Ready" : "Starting\u{2026}").foregroundStyle(.secondary)
                        }
                    }
                }
            } footer: {
                #if CHATTERBOX_DEV
                Text("Chatterbox Dev uses encrypted connections on this local network. Keep your Mac awake to stay connected.")
                #else
                #if CHATTERBOX_RELAY
                Text("New connections use encrypted local pairing. Phones paired with a six-digit code can still use Tailscale until you switch them to local pairing.")
                #else
                Text("Your iPhone can read your sessions and send messages while Chatterbox’s background service runs on this Mac, even with the app closed. It connects over your home Wi-Fi, or through Tailscale.")
                    .foregroundStyle(.secondary)
                #endif
                #endif
            }

            if enabled {
                #if CHATTERBOX_RELAY
                LocalRelaySettings()
                #if !CHATTERBOX_DEV
                MobilePushSettings()
                #endif
                #else
                Section("Pair an iPhone") {
                    LabeledContent("Pairing code") {
                        HStack {
                            Text(server.pairingCode.chunked)
                                .font(.system(.title2, design: .monospaced).weight(.semibold))
                                .textSelection(.enabled)
                            Button("New Code") { server.newPairingCode() }
                        }
                    }
                    LabeledContent("Addresses") {
                        VStack(alignment: .trailing, spacing: 2) {
                            let addresses = CompanionServer.addresses
                            if addresses.isEmpty { Text("Not on a network").foregroundStyle(.secondary) }
                            ForEach(addresses, id: \.self) { ip in
                                Text("\(ip)  \(CompanionServer.isTailscale(ip) ? "Tailscale" : "Wi-Fi")")
                                    .font(.callout.monospaced()).textSelection(.enabled)
                            }
                        }
                    }
                    Text("Open Chatterbox on your iPhone. On the same Wi-Fi it finds this Mac by itself; otherwise enter the Tailscale address. Then type the code.")
                        .font(.caption).foregroundStyle(.secondary)
                }

                MobilePushSettings()
                #endif

                Section("Paired iPhones") {
                    if server.devices.isEmpty {
                        Text("None yet.").foregroundStyle(.secondary)
                    }
                    ForEach(server.devices) { device in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(device.name)
                                if device.encrypted == true { Label("Encrypted", systemImage: "lock.shield").font(.caption) }
                                Text(device.lastSeen.map { "Last used \($0.formatted(.relative(presentation: .named)))" }
                                     ?? "Paired \(device.pairedAt.formatted(date: .abbreviated, time: .omitted))")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Remove", role: .destructive) { server.forget(device) }
                        }
                    }
                }
            }
        }
        .formStyle(WideFormStyle())
        .frame(maxWidth: .infinity)
        .task {
            while !Task.isCancelled {
                await server.refreshProjection()
                try? await Task.sleep(for:.seconds(3))
            }
        }
    }
}

private extension String {
    /// "123 456"
    var chunked: String { count == 6 ? prefix(3) + " " + suffix(3) : self }
}

#if CHATTERBOX_RELAY

private struct LocalRelaySettings: View {
    @State private var message = "Checking the relay…"
    @State private var invite: String?
    @State private var expires = Date.distantPast
    @State private var ready = false
    @State private var waiting = false

    var body: some View {
        Section {
            Label("Chatterbox Relay", systemImage: "lock.shield")
                .font(.headline)
            Text(message).foregroundStyle(.secondary)
            if let invite, let code = invitationImage(invite) {
                HStack(alignment: .center, spacing: 20) {
                    Image(decorative: code, scale: 1)
                        .interpolation(.none).resizable().frame(width: 185, height: 185)
                        .padding(16).background(.white, in: RoundedRectangle(cornerRadius: 10))
                        .accessibilityLabel("One-time pairing QR code")
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Scan with \(Flavor.current.appName) on your phone.").font(.headline)
                        Text("Expires \(expires, style: .relative) from now").foregroundStyle(.secondary)
                        Button("Copy invitation") {
                            let pasteboard = NSPasteboard.general
                            pasteboard.clearContents()
                            pasteboard.setString(invite, forType: .string)
                        }
                        Button("Cancel pairing") { Task { await refresh(cancel: true) } }
                    }
                }
            } else {
                Button("Pair a device…") { Task { await refresh(generate: true) } }
                    .disabled(!ready || waiting)
            }
        } footer: {
            Text("Each invitation works once for 10 minutes. Keep it private. Removing a device revokes its access.")
        }
        .task {
            while !Task.isCancelled {
                await refresh()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private func refresh(generate: Bool = false, cancel: Bool = false) async {
        guard !waiting else { return }
        waiting = true
        defer { waiting = false }
        do {
            let status = try await RuntimeClient.shared.request("devRelayStatus", body: ["generate": .bool(generate), "cancel": .bool(cancel)])
            ready = status["ready"]?.bool == true
            message = status["message"]?.string ?? "Relay unavailable"
            invite = status["invite"]?.string
            expires = Date(timeIntervalSince1970: Double(status["expires"]?.int ?? 0))
        } catch {
            ready = false
            invite = nil
            message = "Waiting for the Dev service…"
        }
    }
}
#endif
