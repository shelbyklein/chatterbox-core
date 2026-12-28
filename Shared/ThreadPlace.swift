import Foundation

/// Where a thread belongs on its own Mac, worked out by that Mac's service
/// (DaemonContext.threadPlaces) and sent to the other Mac's window. A nested thread has the
/// place of the one it sits under.
struct ThreadPlace: Codable, Equatable {
    /// An independent chat: in no Hub, project or agent, so Chats lists it.
    var chat: Bool
    /// Sits inside another thread's card (or is a routine's run), so a Hub doesn't list it.
    var nested: Bool? = nil
    var hubID: UUID? = nil
    /// Its Space or project folder, from the home folder ("~/…"): the Macs' homes differ.
    var folder: String? = nil
    /// When it became its Space's main thread; nil when it isn't one, or from an older service.
    var mainSince: Date? = nil
    /// The same folder on this Mac.
    var localFolder: String? { folder.map { ($0 as NSString).expandingTildeInPath } }
}
