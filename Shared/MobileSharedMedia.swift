import CryptoKit
import Foundation

/// Shared media cache paths, cache keys, binary batch framing, and App Group companion access
/// used by the Mac companion server, the iOS app, and the iOS Notification Service Extension.
enum MobileSharedMedia {
    /// Inline single-image display target (320pt × 3x).
    static let singleDisplayPixels = 960
    /// Multi-image 2-column grid display target (~175pt × 3x; ~60% smaller on cellular/Tailscale).
    static let gridDisplayPixels = 540
    /// Maximum items accepted in one batched media fetch.
    static let maxBatchItems = 12

    /// Shared App Group container when available (real iOS app + extensions); nil for Dev/tests.
    static var groupContainerURL: URL? {
        guard let group = Flavor.current.appGroup else { return nil }
        return FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)
    }

    /// Root Caches directory shared between the main iOS app and Notification Service Extension.
    static var cachesRoot: URL {
        if let group = groupContainerURL {
            return group.appendingPathComponent("Library/Caches", isDirectory: true)
        }
        return FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
    }

    static var imageCacheFolder: URL {
        cachesRoot.appendingPathComponent("Images", isDirectory: true)
    }

    static var mediaCacheFolder: URL {
        cachesRoot.appendingPathComponent("Media", isDirectory: true)
    }

    static func imageCacheKey(chat: UUID, fileID: UUID, revision: String?, size: String) -> String {
        "\(chat.uuidString)|\(fileID.uuidString)|\(revision ?? "")|\(size)"
    }

    static func mediaCacheKey(chat: UUID, fileID: UUID, revision: String?) -> String {
        "\(chat.uuidString)|\(fileID.uuidString)|\(revision ?? "")"
    }

    static func fileName(for key: String) -> String {
        SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func imageCacheFileURL(for key: String, in folder: URL = imageCacheFolder) -> URL {
        folder.appendingPathComponent(fileName(for: key))
    }

    static func mediaCacheFileURL(for key: String, in folder: URL = mediaCacheFolder) -> URL {
        folder.appendingPathComponent(fileName(for: key))
    }

    // MARK: - Binary Batch Framing
    // Each frame is [16-byte big-endian UUID][4-byte big-endian UInt32 payload length][payload bytes].
    // A 0-length frame indicates a skipped/unavailable item without failing the rest of the batch.

    static func encodeBatchFrame(id: UUID, data: Data) -> Data {
        var out = Data()
        out.reserveCapacity(20 + data.count)
        withUnsafeBytes(of: id.uuid) { out.append(contentsOf: $0) }
        var length = UInt32(clamping: data.count).bigEndian
        withUnsafeBytes(of: &length) { out.append(contentsOf: $0) }
        out.append(data)
        return out
    }

    static func decodeBatchFrames(_ data: Data) -> [(id: UUID, data: Data)] {
        var result: [(id: UUID, data: Data)] = []
        var offset = data.startIndex
        while data.distance(from: offset, to: data.endIndex) >= 20 {
            let uuidSlice = data[offset ..< data.index(offset, offsetBy: 16)]
            let uuidBytes = Array(uuidSlice)
            let id = UUID(uuid: (
                uuidBytes[0], uuidBytes[1], uuidBytes[2], uuidBytes[3],
                uuidBytes[4], uuidBytes[5], uuidBytes[6], uuidBytes[7],
                uuidBytes[8], uuidBytes[9], uuidBytes[10], uuidBytes[11],
                uuidBytes[12], uuidBytes[13], uuidBytes[14], uuidBytes[15]
            ))
            let lenStart = data.index(offset, offsetBy: 16)
            let lenEnd = data.index(offset, offsetBy: 20)
            let lenBytes = Array(data[lenStart ..< lenEnd])
            let length = Int(
                (UInt32(lenBytes[0]) << 24) |
                (UInt32(lenBytes[1]) << 16) |
                (UInt32(lenBytes[2]) << 8) |
                UInt32(lenBytes[3])
            )
            let bodyStart = lenEnd
            guard data.distance(from: bodyStart, to: data.endIndex) >= length else { break }
            let bodyEnd = data.index(bodyStart, offsetBy: length)
            if length > 0 {
                result.append((id: id, data: Data(data[bodyStart ..< bodyEnd])))
            }
            offset = bodyEnd
        }
        return result
    }

    /// Streams binary batch frames directly from a downloaded file on disk in 64 KB chunks so
    /// the Notification Service Extension never holds the full batch payload in RAM (24 MB Jetsam cap).
    static func streamBatchFrames(
        from fileURL: URL,
        destinationFor: (UUID) -> URL?
    ) -> [UUID: URL] {
        guard let handle = try? FileHandle(forReadingFrom: fileURL) else { return [:] }
        defer { try? handle.close() }
        var written: [UUID: URL] = [:]
        let fm = FileManager.default
        let chunkSize = 64 * 1024
        while true {
            guard let header = try? handle.read(upToCount: 20), header.count == 20 else { break }
            let uuidBytes = Array(header[0 ..< 16])
            let id = UUID(uuid: (
                uuidBytes[0], uuidBytes[1], uuidBytes[2], uuidBytes[3],
                uuidBytes[4], uuidBytes[5], uuidBytes[6], uuidBytes[7],
                uuidBytes[8], uuidBytes[9], uuidBytes[10], uuidBytes[11],
                uuidBytes[12], uuidBytes[13], uuidBytes[14], uuidBytes[15]
            ))
            let length = Int(
                (UInt32(header[16]) << 24) |
                (UInt32(header[17]) << 16) |
                (UInt32(header[18]) << 8) |
                UInt32(header[19])
            )
            guard length > 0 else { continue }
            guard let dest = destinationFor(id) else {
                let currentOffset = (try? handle.offset()) ?? 0
                try? handle.seek(toOffset: currentOffset + UInt64(length))
                continue
            }
            let temp = dest.appendingPathExtension("tmp.\(UUID().uuidString)")
            fm.createFile(atPath: temp.path, contents: nil)
            guard let out = try? FileHandle(forWritingTo: temp) else {
                try? fm.removeItem(at: temp)
                break
            }
            var remaining = length
            var ok = true
            while remaining > 0 {
                let take = min(chunkSize, remaining)
                guard let chunk = try? handle.read(upToCount: take), !chunk.isEmpty else {
                    ok = false
                    break
                }
                do {
                    try out.write(contentsOf: chunk)
                } catch {
                    ok = false
                    break
                }
                remaining -= chunk.count
            }
            try? out.close()
            if ok {
                try? fm.removeItem(at: dest)
                if (try? fm.moveItem(at: temp, to: dest)) != nil {
                    written[id] = dest
                } else {
                    try? fm.removeItem(at: temp)
                }
            } else {
                try? fm.removeItem(at: temp)
                break
            }
        }
        return written
    }

    // MARK: - App Group Extension Credentials

    struct ExtensionAccess: Codable, Sendable, Equatable {
        var hosts: [String]
        var port: UInt16
        var token: String
    }

    private static var accessFileURL: URL? {
        groupContainerURL?
            .appendingPathComponent("Library/Application Support", isDirectory: true)
            .appendingPathComponent("companion-access.json")
    }

    static func saveAccess(_ access: ExtensionAccess) {
        guard let url = accessFileURL else { return }
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(access) else { return }
        #if os(iOS)
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try? data.write(to: url, options: .atomic)
        #endif
    }

    static func loadAccess() -> ExtensionAccess? {
        guard let url = accessFileURL, let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(ExtensionAccess.self, from: data)
    }

    static func clearAccess() {
        guard let url = accessFileURL else { return }
        try? FileManager.default.removeItem(at: url)
    }
}
