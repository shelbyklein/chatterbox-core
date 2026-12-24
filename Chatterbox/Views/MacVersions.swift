import SwiftUI

/// Settings → What's New on the Mac: this Mac, the other one and the paired phones with their
/// versions, above what changed.
struct MacWhatsNew: View {
    private var server: CompanionServer { .shared }

    private var devices: [DeviceVersion] {
        let service = RuntimeClient.usesDaemon ? RuntimeClient.shared.serviceVersion : .current
        var list = [DeviceVersion(id: "this-mac", name: Flavor.localComputer, icon: icon(Flavor.localComputer),
                                  version: service, window: .current)]
        if Flavor.studioConfigured {
            let peer = StudioClient.shared
            list.append(DeviceVersion(id: "other-mac", name: Flavor.otherComputer, icon: icon(Flavor.otherComputer),
                                      version: AppVersion(peer.peerVersion), offline: peer.directoryError != nil))
        }
        // A phone put away long ago isn't one to keep up to date.
        let recent = Date().addingTimeInterval(-30 * 86_400)
        for phone in server.devices where (phone.lastSeen ?? phone.pairedAt) > recent {
            list.append(DeviceVersion(id: phone.id.uuidString, name: phone.name, icon: "iphone", version: AppVersion(phone.version)))
        }
        return list
    }

    private func icon(_ computer: String) -> String { computer == "MacBook" ? "laptopcomputer" : "macstudio" }

    var body: some View {
        ChangelogList(devices: devices)
            .task {
                while !Task.isCancelled {
                    await server.refreshProjection()
                    try? await Task.sleep(for: .seconds(3))
                }
            }
    }
}
