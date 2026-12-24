import SwiftUI

/// Settings → What's New on the phone: this phone and its Macs with their versions, above what
/// changed.
struct MobileWhatsNew: View {
    @Environment(MobileStore.self) private var store
    var body: some View { ChangelogList(devices: DeviceVersion.phoneAndMacs(store)) }
}

extension DeviceVersion {
    @MainActor static func phoneAndMacs(_ store: MobileStore) -> [DeviceVersion] {
        var macs = store.connection == nil ? [] : [store]
        #if CHATTERBOX_RELAY
        if let hosts = store.hosts { macs = hosts.paired }
        #endif
        let phone = DeviceVersion(id: "this-phone", name: "This \(UIDevice.current.model)", icon: "iphone", version: .current)
        return [phone] + macs.map { mac in
            // A list from this launch without a version is from a Mac too old to say; a saved one
            // may just predate this phone's own update.
            let version = AppVersion(mac.chatList?.version) ?? (mac.hasRefreshedChats ? .unversioned : nil)
            let name = mac.computerFullDisplayName
            return DeviceVersion(id: "mac-" + mac.computerKey, name: name,
                                 icon: name.localizedCaseInsensitiveContains("macbook") ? "laptopcomputer" : "macstudio",
                                 version: version, window: AppVersion(mac.chatList?.windowVersion), offline: mac.isStale)
        }
    }
}
