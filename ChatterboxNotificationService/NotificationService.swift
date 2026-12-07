import Foundation
import UserNotifications

/// Runs when a Chatterbox push notification with `mutable-content: 1` arrives (even while the
/// app is closed or the phone is locked). Fetches the reply's newest display images/GIFs from
/// the Mac over LAN or Tailscale, writes them straight into the shared App Group cache so
/// opening the chat is instant, and attaches the first image as a rich notification preview.
final class NotificationService: UNNotificationServiceExtension {
    private let lock = NSLock()
    private var contentHandler: ((UNNotificationContent) -> Void)?
    private var bestAttemptContent: UNMutableNotificationContent?
    private var workTask: Task<Void, Never>?

    private struct PushMedia {
        let id: UUID
        let name: String
        let revision: String?
        let maxPixels: Int?
        let isImage: Bool
    }

    override func didReceive(_ request: UNNotificationRequest,
                             withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void) {
        let mutable = (request.content.mutableCopy() as? UNMutableNotificationContent) ?? UNMutableNotificationContent()
        lock.lock()
        self.contentHandler = contentHandler
        self.bestAttemptContent = mutable
        lock.unlock()

        let userInfo = request.content.userInfo
        guard let chatString = userInfo["chat"] as? String,
              let chatID = UUID(uuidString: chatString),
              let rawMedia = userInfo["media"] as? [[String: Any]],
              let access = MobileSharedMedia.loadAccess(),
              !access.hosts.isEmpty else {
            finish(with: mutable)
            return
        }

        let media: [PushMedia] = rawMedia.prefix(4).compactMap { dict in
            guard let idString = dict["id"] as? String,
                  let id = UUID(uuidString: idString),
                  let name = dict["name"] as? String else { return nil }
            let revision = dict["rev"] as? String
            let maxPixels = dict["max"] as? Int
            let isImage = dict["isImage"] as? Bool ?? true
            return PushMedia(id: id, name: name, revision: revision, maxPixels: maxPixels, isImage: isImage)
        }
        guard !media.isEmpty else {
            finish(with: mutable)
            return
        }

        workTask = Task { [weak self] in
            guard let self else { return }
            let fetched = await Self.fetchMedia(media, chatID: chatID, access: access)
            guard !Task.isCancelled else { return }

            let imageFolder = MobileSharedMedia.imageCacheFolder
            let mediaFolder = MobileSharedMedia.mediaCacheFolder
            try? FileManager.default.createDirectory(at: imageFolder, withIntermediateDirectories: true)
            try? FileManager.default.createDirectory(at: mediaFolder, withIntermediateDirectories: true)

            var previewAttachment: UNNotificationAttachment?
            for item in media {
                guard let data = fetched[item.id], !data.isEmpty else { continue }
                if item.isImage {
                    let size = item.maxPixels.map(String.init) ?? "full"
                    let key = MobileSharedMedia.imageCacheKey(chat: chatID, fileID: item.id, revision: item.revision, size: size)
                    let url = MobileSharedMedia.imageCacheFileURL(for: key, in: imageFolder)
                    try? data.write(to: url, options: .atomic)
                } else {
                    let key = MobileSharedMedia.mediaCacheKey(chat: chatID, fileID: item.id, revision: item.revision)
                    let url = MobileSharedMedia.mediaCacheFileURL(for: key, in: mediaFolder)
                    try? data.write(to: url, options: .atomic)
                }
                if previewAttachment == nil {
                    previewAttachment = Self.makeNotificationAttachment(id: item.id, data: data, fallbackName: item.name)
                }
            }

            if let attachment = previewAttachment {
                mutable.attachments = [attachment]
            }
            self.finish(with: mutable)
        }
    }

    override func serviceExtensionTimeWillExpire() {
        workTask?.cancel()
        workTask = nil
        lock.lock()
        let content = bestAttemptContent
        lock.unlock()
        if let content { finish(with: content) }
    }

    private func finish(with content: UNNotificationContent) {
        lock.lock()
        let handler = contentHandler
        contentHandler = nil
        bestAttemptContent = nil
        lock.unlock()
        handler?(content)
    }

    // MARK: - Networking

    private static func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 18
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }

    private static func hostURL(host: String, port: UInt16, path: String) -> URL? {
        let address = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        return URL(string: "http://\(address):\(port)\(path)")
    }

    private static func fetchMedia(_ items: [PushMedia], chatID: UUID, access: MobileSharedMedia.ExtensionAccess) async -> [UUID: Data] {
        let session = makeSession()
        defer { session.invalidateAndCancel() }

        // 1. Find the first responsive host (fast 3s probe so a dead home LAN IP doesn't waste time on 5G/Tailscale).
        var activeHost: String?
        for host in access.hosts {
            if Task.isCancelled { return [:] }
            guard let url = hostURL(host: host, port: access.port, path: "/v1/addresses") else { continue }
            var req = URLRequest(url: url, timeoutInterval: 3)
            req.setValue(access.token, forHTTPHeaderField: "X-Chatterbox-Token")
            if let (_, response) = try? await session.data(for: req),
               let http = response as? HTTPURLResponse, http.statusCode == 200 {
                activeHost = host
                break
            }
        }
        guard let host = activeHost else { return [:] }

        // 2. Fetch all reply media in one single batched round-trip.
        if let batchURL = hostURL(host: host, port: access.port, path: "/v1/chats/\(chatID.uuidString)/files/batch") {
            let entries: [[String: Any]] = items.map { item in
                var entry: [String: Any] = ["id": item.id.uuidString]
                if let max = item.maxPixels { entry["max"] = max }
                return entry
            }
            if let body = try? JSONSerialization.data(withJSONObject: ["items": entries]) {
                var req = URLRequest(url: batchURL, timeoutInterval: 15)
                req.httpMethod = "POST"
                req.httpBody = body
                req.setValue(access.token, forHTTPHeaderField: "X-Chatterbox-Token")
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                if let (data, response) = try? await session.data(for: req),
                   let http = response as? HTTPURLResponse, http.statusCode == 200 {
                    let frames = MobileSharedMedia.decodeBatchFrames(data)
                    if !frames.isEmpty {
                        var byID: [UUID: Data] = [:]
                        for frame in frames { byID[frame.id] = frame.data }
                        return byID
                    }
                }
            }
        }

        // 3. Fallback to individual GETs for older Mac daemons that don't have /files/batch yet.
        var out: [UUID: Data] = [:]
        for item in items {
            if Task.isCancelled { break }
            let query = item.maxPixels.map { "?max=\($0)" } ?? ""
            guard let url = hostURL(host: host, port: access.port, path: "/v1/chats/\(chatID.uuidString)/files/\(item.id.uuidString)\(query)") else { continue }
            var req = URLRequest(url: url, timeoutInterval: 8)
            req.setValue(access.token, forHTTPHeaderField: "X-Chatterbox-Token")
            if let (data, response) = try? await session.data(for: req),
               let http = response as? HTTPURLResponse, http.statusCode == 200, !data.isEmpty {
                out[item.id] = data
            }
        }
        return out
    }

    private static func makeNotificationAttachment(id: UUID, data: Data, fallbackName: String) -> UNNotificationAttachment? {
        let ext = detectedExtension(for: data, fallbackName: fallbackName)
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("push-\(id.uuidString).\(ext)")
        do {
            try data.write(to: tempURL, options: .atomic)
            return try UNNotificationAttachment(identifier: id.uuidString, url: tempURL, options: nil)
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            return nil
        }
    }

    private static func detectedExtension(for data: Data, fallbackName: String) -> String {
        let bytes = Array(data.prefix(8))
        if bytes.count >= 4, bytes[0] == 0x89, bytes[1] == 0x50, bytes[2] == 0x4E, bytes[3] == 0x47 { return "png" }
        if bytes.count >= 4, bytes[0] == 0x47, bytes[1] == 0x49, bytes[2] == 0x46, bytes[3] == 0x38 { return "gif" }
        if bytes.count >= 3, bytes[0] == 0xFF, bytes[1] == 0xD8, bytes[2] == 0xFF { return "jpg" }
        let ext = (fallbackName as NSString).pathExtension.lowercased()
        if ["jpg", "jpeg", "png", "gif"].contains(ext) { return ext }
        return "jpg"
    }
}
