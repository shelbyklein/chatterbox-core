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
              // The saved address is the first Mac's; another Mac's pictures aren't there.
              (userInfo["host"] as? String ?? "primary") == "primary",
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
            let imageFolder = MobileSharedMedia.imageCacheFolder
            let mediaFolder = MobileSharedMedia.mediaCacheFolder
            try? FileManager.default.createDirectory(at: imageFolder, withIntermediateDirectories: true)
            try? FileManager.default.createDirectory(at: mediaFolder, withIntermediateDirectories: true)

            let destinations: [UUID: URL] = Dictionary(uniqueKeysWithValues: media.map { item in
                let url: URL
                if item.isImage {
                    let size = item.maxPixels.map(String.init) ?? "full"
                    let key = MobileSharedMedia.imageCacheKey(chat: chatID, fileID: item.id, revision: item.revision, size: size)
                    url = MobileSharedMedia.imageCacheFileURL(for: key, in: imageFolder)
                } else {
                    let key = MobileSharedMedia.mediaCacheKey(chat: chatID, fileID: item.id, revision: item.revision)
                    url = MobileSharedMedia.mediaCacheFileURL(for: key, in: mediaFolder)
                }
                return (item.id, url)
            })

            let fetched = await Self.fetchMediaToDisk(media, chatID: chatID, access: access, destinations: destinations)
            guard !Task.isCancelled else { return }

            var previewAttachment: UNNotificationAttachment?
            for item in media {
                guard let cachedURL = fetched[item.id] else { continue }
                if previewAttachment == nil {
                    previewAttachment = Self.makeNotificationAttachment(id: item.id, fileURL: cachedURL, fallbackName: item.name)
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

    /// Streams reply media directly to disk via `URLSession.download(for:)` so peak memory stays
    /// well below the 24 MB Notification Service Extension Jetsam limit even for multi-MB GIF batches.
    private static func fetchMediaToDisk(
        _ items: [PushMedia],
        chatID: UUID,
        access: MobileSharedMedia.ExtensionAccess,
        destinations: [UUID: URL]
    ) async -> [UUID: URL] {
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

        // 2. Fetch all reply media in one single batched round-trip, streamed straight to disk.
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
                if let (tempURL, response) = try? await session.download(for: req) {
                    defer { try? FileManager.default.removeItem(at: tempURL) }
                    if let http = response as? HTTPURLResponse, http.statusCode == 200 {
                        let written = MobileSharedMedia.streamBatchFrames(from: tempURL) { destinations[$0] }
                        if !written.isEmpty { return written }
                    }
                }
            }
        }

        // 3. Fallback to individual streamed GETs for older Mac daemons that don't have /files/batch yet.
        let fm = FileManager.default
        var out: [UUID: URL] = [:]
        for item in items {
            if Task.isCancelled { break }
            guard let dest = destinations[item.id] else { continue }
            let query = item.maxPixels.map { "?max=\($0)" } ?? ""
            guard let url = hostURL(host: host, port: access.port, path: "/v1/chats/\(chatID.uuidString)/files/\(item.id.uuidString)\(query)") else { continue }
            var req = URLRequest(url: url, timeoutInterval: 8)
            req.setValue(access.token, forHTTPHeaderField: "X-Chatterbox-Token")
            if let (tempURL, response) = try? await session.download(for: req) {
                if let http = response as? HTTPURLResponse, http.statusCode == 200,
                   let size = (try? tempURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size > 0 {
                    try? fm.removeItem(at: dest)
                    if (try? fm.moveItem(at: tempURL, to: dest)) != nil {
                        out[item.id] = dest
                    } else {
                        try? fm.removeItem(at: tempURL)
                    }
                } else {
                    try? fm.removeItem(at: tempURL)
                }
            }
        }
        return out
    }

    private static func makeNotificationAttachment(id: UUID, fileURL: URL, fallbackName: String) -> UNNotificationAttachment? {
        let header: Data
        if let handle = try? FileHandle(forReadingFrom: fileURL) {
            header = (try? handle.read(upToCount: 8)) ?? Data()
            try? handle.close()
        } else {
            header = Data()
        }
        let ext = detectedExtension(for: header, fallbackName: fallbackName)
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("push-\(id.uuidString).\(ext)")
        do {
            try? FileManager.default.removeItem(at: tempURL)
            try FileManager.default.copyItem(at: fileURL, to: tempURL)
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
