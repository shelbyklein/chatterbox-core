import SwiftUI

extension DeviceVersion.State {
    var icon: String {
        switch self {
        case .current: "checkmark.circle.fill"
        case .behind: "arrow.down.circle.fill"
        case .reopen: "arrow.clockwise.circle.fill"
        case .unknown: "questionmark.circle"
        }
    }
    var color: Color {
        switch self {
        case .current: .green
        case .behind, .reopen: .orange
        case .unknown: .secondary
        }
    }
}

/// Settings → What's New, on top: every device's version, and what the ones behind haven't got.
struct VersionsSection: View {
    let devices: [DeviceVersion]

    var body: some View {
        let newest = DeviceVersion.newest(devices), summary = DeviceVersion.summary(devices)
        Section("Versions") {
            Label { Text(summary.text).font(.headline) } icon: {
                Image(systemName: summary.state.icon).foregroundStyle(summary.state.color)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("versions-summary")
            ForEach(devices) { device in
                let missing = device.state(newest: newest) == .behind ? device.version?.missing() ?? [] : []
                if missing.isEmpty {
                    row(device, newest: newest, missing: 0)
                } else {
                    DisclosureGroup {
                        ForEach(missing, id: \.self) { change in
                            Text(LocalizedStringKey(change)).font(.callout).foregroundStyle(.secondary).padding(.vertical, 2)
                        }
                    } label: { row(device, newest: newest, missing: missing.count) }
                }
            }
        }
    }

    private func row(_ device: DeviceVersion, newest: AppVersion, missing: Int) -> some View {
        let state = device.state(newest: newest)
        return HStack(spacing: 10) {
            Image(systemName: device.icon).foregroundStyle(.secondary).frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(device.name)
                Text(note(device, state, missing) + (device.offline && device.version != nil ? " · Offline, last seen version" : ""))
                    .font(.caption).foregroundStyle(state == .behind || state == .reopen ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
            }
            Spacer(minLength: 8)
            if let version = device.version, version != .unversioned {
                Text(version.text).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("version-\(device.id)")
    }

    private func note(_ device: DeviceVersion, _ state: DeviceVersion.State, _ missing: Int) -> String {
        switch state {
        case .current: "Up to date"
        case .behind where device.version == .unversioned: "Needs an update (too old to say its version)"
        case .behind: missing == 0 ? "Needs an update" : "\(missing) \(missing == 1 ? "change" : "changes") behind"
        case .reopen: "Updated. Quit and reopen Chatterbox to finish."
        case .unknown: "Hasn’t connected yet"
        }
    }
}
