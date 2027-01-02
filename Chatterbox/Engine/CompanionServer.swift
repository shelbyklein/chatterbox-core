import ImageIO
import UniformTypeIdentifiers
import CryptoKit
import CoreGraphics
import Foundation
import Network
import Observation

/// Serves the Chatterbox iPhone app: the chat list, each chat's transcript, and sending
/// messages. It answers only the home network and Tailscale, only phones paired with the
/// code shown in Settings, and only while it's turned on there. It runs while Chatterbox is open.
@MainActor
@Observable
final class CompanionServer {
    static let shared = CompanionServer()

    struct Device: Codable, Identifiable, Equatable {
        var id = UUID()
        var name: String
        /// SHA-256 of the phone's token; the token itself isn't kept.
        var tokenHash: String
        var pairedAt = Date()
        var lastSeen: Date?
        var push: Companion.PushRegistration? = nil
        /// Which app paired, on pairings saved by older versions. Only Chatterbox's are kept.
        var product: String? = nil
        // Missing for existing pairings and connectors. New phone tokens are
        // valid only after the gateway verifies the client certificate.
        var encrypted: Bool? = nil
        var replacing: UUID? = nil
        /// What it last said it runs (AppVersion.text; "0": from before versions).
        var version: String? = nil
    }

    /// The version each open Chatterbox window said it runs, by its connection (RuntimeServer).
    @ObservationIgnored var windowVersions: [UUID: String] = [:]
    private var windowVersion: String? {
        windowVersions.values.compactMap { AppVersion($0) }.min()?.text
    }

    static let enabledKey = "companionEnabled"
    private static let devicesKey = "companionDevices"

    private(set) var isRunning = false
    private(set) var problem: String?
    private(set) var devices: [Device] = []
    /// The code a phone enters to pair. A new one comes after each pairing and after
    /// too many wrong tries.
    private(set) var pairingCode = CompanionServer.newCode()

    @ObservationIgnored weak var model: AppModel?
    @ObservationIgnored private var listener: NWListener?
    @ObservationIgnored private var failedPairings = 0
    @ObservationIgnored private let mutations = CompanionMutationLedger()
    @ObservationIgnored private var chatListCache: (listRevision: Int, modelRevision: Int, pinned: [String], viewIcons: [String: String], colors: Companion.ModelColors?, pressure: Companion.Pressure?, window: String?, at: Date, response: HTTPResponse)?
    @ObservationIgnored private var chatListVersion = 0

    private final class CachedThumbnail: NSObject {
        let data: Data
        let contentType: String
        init(data: Data, contentType: String) { self.data = data; self.contentType = contentType }
    }
    /// Thread-safe bounded thumbnail cache (`NSCache` is thread-safe, wrapped for Swift 6 Sendable).
    private final class ThumbnailCache: @unchecked Sendable {
        static let shared = ThumbnailCache()
        private let cache: NSCache<NSString, CachedThumbnail> = {
            let cache = NSCache<NSString, CachedThumbnail>()
            cache.countLimit = 200
            cache.totalCostLimit = 32 * 1024 * 1024
            return cache
        }()
        func get(_ key: String) -> (Data, String)? {
            cache.object(forKey: key as NSString).map { ($0.data, $0.contentType) }
        }
        func set(_ key: String, data: Data, contentType: String) {
            cache.setObject(CachedThumbnail(data: data, contentType: contentType), forKey: key as NSString, cost: data.count)
        }

        /// Produces (and caches) a resized JPEG/PNG for `source` up to `side` pixels on its longer edge.
        /// Returns nil if `fallback` is true and the image is already small enough (caller sends original).
        nonisolated static func render(source: URL, side: Int, fallback: Bool) -> (Data, String)? {
            let values = try? source.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            let mtime = values?.contentModificationDate?.timeIntervalSince1970 ?? 0
            let fileSize = values?.fileSize ?? 0
            let cacheKey = "\(source.path)|\(mtime)|\(fileSize)|\(side)|\(fallback ? 1 : 0)"
            if let hit = ThumbnailCache.shared.get(cacheKey) { return hit }
            guard let image = CGImageSourceCreateWithURL(source as CFURL, nil) else { return nil }
            let properties = CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [CFString: Any]
            let width = properties?[kCGImagePropertyPixelWidth] as? Int ?? 0
            let height = properties?[kCGImagePropertyPixelHeight] as? Int ?? 0
            // Already small enough: the original goes as it is.
            if fallback, width > 0, max(width, height) <= side { return nil }
            guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(image, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: side,
                  ] as CFDictionary) else { return nil }
            // Transparency (a logo, an icon) stays: PNG. Everything else: JPEG, much smaller.
            let hasCGAlpha = thumbnail.alphaInfo != .none && thumbnail.alphaInfo != .noneSkipFirst && thumbnail.alphaInfo != .noneSkipLast
            let alpha = (properties?[kCGImagePropertyHasAlpha] as? Bool ?? false) || hasCGAlpha
            let type = alpha ? UTType.png : UTType.jpeg
            let data = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else { return nil }
            CGImageDestinationAddImage(destination, thumbnail, alpha ? nil : [kCGImageDestinationLossyCompressionQuality: 0.82] as CFDictionary)
            guard CGImageDestinationFinalize(destination) else { return nil }
            let encoded = data as Data
            let mime = alpha ? "image/png" : "image/jpeg"
            ThumbnailCache.shared.set(cacheKey, data: encoded, contentType: mime)
            return (encoded, mime)
        }
    }

    /// Pre-warms resized display thumbnails in ThumbnailCache right as a turn ends so the phone
    /// (and Notification Service Extension) get ~0ms responses.
    static func prewarmThumbnails(for session: ChatSession) {
        let targets = CompanionMapper.latestReplyImageTargets(for: session)
        guard !targets.isEmpty else { return }
        Task.detached(priority: .utility) {
            for target in targets {
                _ = ThumbnailCache.render(source: target.url, side: target.maxPixels, fallback: true)
            }
        }
    }

    private init() {
        if let data = AppPreferences.defaults.data(forKey: Self.devicesKey),
           let saved = try? JSONDecoder().decode([Device].self, from: data) {
            devices = Self.chatterboxDevices(saved)
        }
    }

    var isEnabled: Bool { AppPreferences.defaults.bool(forKey: Self.enabledKey) }

    /// Pairings another app made in older versions are dropped.
    static func chatterboxDevices(_ saved: [Device]) -> [Device] {
        saved.filter { ($0.product ?? "chatterbox") == "chatterbox" }
    }

    #if !CHATTERBOX_HEADLESS
    func refreshProjection() async {
        guard RuntimeClient.usesDaemon else{return}
        do {
            let status=try await RuntimeClient.shared.request("companionStatus")
            isRunning=status["running"]?.bool ?? false;problem=status["problem"]?.string
            pairingCode=status["pairingCode"]?.string ?? ""
            devices=try status["devices"]?.decode([Device].self) ?? []
            AppPreferences.defaults.set(status["enabled"]?.bool ?? false,forKey:Self.enabledKey)
        }catch{problem=error.localizedDescription;isRunning=false}
    }
    #endif

    /// CHATTERBOX_COMPANION_PORT keeps tests off the port the real app uses.
    static var port: UInt16 {
        ProcessInfo.processInfo.environment["CHATTERBOX_COMPANION_PORT"].flatMap(UInt16.init) ?? Companion.port
    }

    func setEnabled(_ on: Bool) {
        #if !CHATTERBOX_HEADLESS
        if RuntimeClient.usesDaemon {RuntimeClient.shared.command("companion",body:["enabled":.bool(on)]);return}
        #endif
        AppPreferences.defaults.set(on, forKey: Self.enabledKey)
        #if CHATTERBOX_HEADLESS
        try? RuntimePreferences.persistCurrent()
        #endif
        on ? start() : stop()
    }

    func start() {
        guard listener == nil else { return }
        do {
            let parameters = NWParameters.tcp
            parameters.allowLocalEndpointReuse = true
            #if CHATTERBOX_DEV
            // HTTPS terminates in the Mac gateway. The old wire protocol never leaves loopback.
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: Self.port)!)
            let listener = try NWListener(using: parameters)
            #else
            let listener = try NWListener(using: parameters, on: NWEndpoint.Port(rawValue: Self.port)!)
            // A test copy on its own port stays off Bonjour, so phones don't see a second Mac.
            if Self.port == Companion.port {
                listener.service = NWListener.Service(name: Host.current().localizedName ?? "Chatterbox", type: Companion.serviceType)
            }
            #endif
            listener.stateUpdateHandler = { [weak self] state in
                Task { @MainActor in self?.listenerChanged(state) }
            }
            listener.newConnectionHandler = { [weak self] connection in
                Task { @MainActor in self?.accept(connection) }
            }
            listener.start(queue: .main)
            self.listener = listener
        } catch {
            problem = "Couldn't start: \(error.localizedDescription)"
        }
    }

    func stop() {
        #if CHATTERBOX_RELAY && CHATTERBOX_HEADLESS
        DevRelay.shared.stop()
        #endif
        listener?.cancel()
        listener = nil
        isRunning = false
    }

    func newPairingCode() {
        #if !CHATTERBOX_HEADLESS
        if RuntimeClient.usesDaemon {RuntimeClient.shared.command("companion",body:["newCode":true]);return}
        #endif
        pairingCode = Self.newCode(); failedPairings = 0
    }

    func forget(_ device: Device) {
        #if !CHATTERBOX_HEADLESS
        if RuntimeClient.usesDaemon {RuntimeClient.shared.command("companion",body:["forget":.string(device.id.uuidString)]);return}
        #endif
        devices.removeAll { $0.id == device.id || $0.replacing == device.id }
        saveDevices()
    }

    /// Where a phone can reach this Mac: its home-network and Tailscale addresses.
    static var addresses: [String] {
        var result: [String] = []
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return [] }
        defer { freeifaddrs(list) }
        for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
            guard let address = pointer.pointee.ifa_addr, address.pointee.sa_family == UInt8(AF_INET) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(cString: host)
            if ip != "127.0.0.1", allowed(ipv4: ip) { result.append(ip) }
        }
        // Tailscale (100.64.0.0/10) first: it works away from home too.
        return result.sorted { isTailscale($0) && !isTailscale($1) }
    }

    static func isTailscale(_ ip: String) -> Bool {
        let parts = ip.split(separator: ".").compactMap { Int($0) }
        return parts.count == 4 && parts[0] == 100 && (64...127).contains(parts[1])
    }

    // MARK: - Connections

    private func listenerChanged(_ state: NWListener.State) {
        switch state {
        case .ready:
            #if CHATTERBOX_RELAY && CHATTERBOX_HEADLESS
            if isEnabled, listener != nil { DevRelay.shared.start() }
            #endif
            isRunning = true
            problem = nil
        case .failed(let error):
            isRunning = false
            problem = "Stopped: \(error.localizedDescription)"
            listener = nil
        case .cancelled:
            isRunning = false
        default:
            break
        }
    }

    private func accept(_ connection: NWConnection) {
        guard Self.isAllowed(connection.endpoint) else {
            connection.cancel()
            return
        }
        connection.start(queue: .main)
        receive(on: connection, buffer: HTTPRequestBuffer())
    }

    /// Reads one request (headers, then a body up to its Content-Length), answers it, and closes.
    private func receive(on connection: NWConnection, buffer: HTTPRequestBuffer) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            Task { @MainActor in
                guard let self else { return connection.cancel() }
                if let data { buffer.append(data) }
                if buffer.count > Companion.maxRequestBytes || error != nil { return connection.cancel() }
                switch buffer.parse() {
                case .request(let request):
                    #if CHATTERBOX_RELAY && CHATTERBOX_HEADLESS
                    guard self.isEnabled else { connection.cancel(); return }
                    var request = request
                    if let credential = request.headers.removeValue(forKey: "x-chatterbox-gateway") {
                        guard case .hostPort(.ipv4(let peer), _) = connection.endpoint,
                              peer.rawValue == Data([127, 0, 0, 1]),
                              !DevRelay.shared.access.isEmpty, credential == DevRelay.shared.access else {
                            connection.cancel()
                            return
                        }
                        request.fromGateway = true
                    }
                    // Only old, already registered phones may use the legacy listener.
                    if !request.fromGateway && (Flavor.current.isDev || request.path == "/v1/pair") {
                        connection.cancel()
                        return
                    }
                    #endif
                    let started = Date()
                    let response = await self.respondAsync(to: request)
                    // Images and files the phone loads: which address, how big, how long, in the
                    // service log, to tell a slow Mac from a slow path when one sits spinning.
                    let traced = request.method == "GET" && (request.path.contains("/files/") || request.path.contains("/thumbnail/"))
                    let answered = Date().timeIntervalSince(started)
                    @MainActor func trace(_ bytes: Int?) {
                        guard traced else { return }
                        let size = bytes.map { String(format: "%.0f KB", Double($0) / 1024) } ?? "a file"
                        RuntimeHooks.note(String(format: "Phone image %@ (%@) via %@: %d, answered in %.2fs, sent in %.2fs",
                                                 request.path.split(separator: "/").last.map(String.init) ?? "?",
                                                 size, "\(connection.endpoint)", response.status, answered, Date().timeIntervalSince(started)))
                    }
                    if let file = response.fileURL {
                        if traced { trace((try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int) ?? nil) }
                        HTTPFileTransfer(connection: connection, url: file, contentType: response.contentType).start()
                    } else {
                        let data = response.data
                        connection.send(content: data, completion: .contentProcessed { _ in
                            Task { @MainActor in trace(data.count) }
                            connection.cancel()
                        })
                    }
                case .invalid:
                    let response = HTTPResponse.error(400, "Bad request.")
                    connection.send(content: response.data, completion: .contentProcessed { _ in connection.cancel() })
                case .incomplete where isComplete:
                    connection.cancel()
                case .incomplete:
                    self.receive(on: connection, buffer: buffer)
                }
            }
        }
    }

    // MARK: - Routes

    func respondAsync(to request:HTTPRequest) async -> HTTPResponse {
        if request.path == "/v1/browser" || request.path.hasPrefix("/v1/browser/") {
            guard authorize(request) != nil else { return .error(401, "Pair this device again.") }
            if request.path == "/v1/browser/library", request.method == "POST" {
                guard let model, let action = try? Companion.decoder.decode(BrowserLibrary.Request.self, from: request.body) else {
                    return .error(400, "Invalid tab request.")
                }
                do { return .json(try await BrowserHousekeeping.shared.perform(action) { model.sessions }) }
                catch { return .error(409, error.localizedDescription) }
            }
            return await DaemonBrowserBridge.shared.handle(request) { [weak self] in
                for session in self?.model?.sessions ?? [] where session.record.backend == .claude {
                    session.restartClaudeForNewTools()
                }
            }
        }
        // A piece of a reply, read in the Mac's voice. Changes nothing, so it isn't kept with the mutations.
        if request.method == "POST", request.path == "/v1/voice/speech" {
            guard authorize(request) != nil else { return .error(401, "Pair this device again.") }
            guard let words = (try? Companion.decoder.decode(Companion.SpeechRequest.self, from: request.body))?.text,
                  (1...2000).contains(words.count) else { return .error(400, "Nothing to read.") }
            do { return HTTPResponse(status: 200, contentType: "audio/mp4", body: try await RuntimeHooks.speech(words)) }
            catch { return .error(409, error.localizedDescription) }
        }
        if request.method == "GET", request.path == "/v1/project-folders" {
            guard authorize(request) != nil else { return .error(401, "Pair this device again.") }
            let path = request.query["path"]
            return await Task.detached(priority: .userInitiated) {
                do { return HTTPResponse.json(try ChatPromotion.folders(at: path)) }
                catch { return HTTPResponse.error(400, error.localizedDescription) }
            }.value
        }
        let restartParts = request.path.split(separator: "/").map(String.init)
        if request.method == "POST", restartParts.count == 4,
           restartParts[0] == "v1", restartParts[1] == "chats", restartParts[3] == "restart" {
            guard let device = authorize(request) else { return .error(401, "Pair this device again.") }
            guard let model, let id = UUID(uuidString: restartParts[2]), let target = model.sessions.first(where: { $0.id == id }) else {
                return .error(404, "That session is gone.")
            }
            var response = await mutations.respondAsync(device: device.id, request: request) {
                guard !target.isRestartingThread, !target.awaitingHostResume else { return .error(409, "This thread is reconnecting. Try again shortly.") }
                await target.restartThread()
                guard target.threadRestartStatus?.hasPrefix("Thread restarted.") == true else {
                    return .error(409, target.threadRestartStatus ?? "Couldn't restart. History and draft are kept.")
                }
                return .json(CompanionMapper.detail(target, model: model))
            }
            response.headers.merge(mutations.headers()) { _, new in new }
            return response
        }
        if request.method == "POST", restartParts.count == 5,
           restartParts[0] == "v1", restartParts[1] == "chats", restartParts[3] == "files", restartParts[4] == "batch" {
            guard authorize(request) != nil else { return .error(401, "Pair this device again.") }
            guard let session = session(restartParts[2]) else { return .error(404, "That session is gone.") }
            guard let batch = try? Companion.decoder.decode(Companion.BatchFilesRequest.self, from: request.body) else {
                return .error(400, "Bad batch request.")
            }
            session.ensureHistory()
            let entries = Array(batch.items.prefix(MobileSharedMedia.maxBatchItems))
            var resolved: [(id: UUID, url: URL, maxSide: Int?)] = []
            for entry in entries {
                let clamped = entry.max.map { min(4096, max(200, $0)) }
                if let file = session.allAttachments.first(where: { $0.id == entry.id }) {
                    resolved.append((entry.id, file.url, clamped))
                } else if let url = referencedFile(entry.id, in: session) {
                    resolved.append((entry.id, url, clamped))
                }
            }
            let payload = await Task.detached(priority: .userInitiated) { () -> Data in
                var byID: [UUID: Data] = [:]
                await withTaskGroup(of: (UUID, Data?).self) { group in
                    for item in resolved {
                        group.addTask {
                            if let maxSide = item.maxSide, MediaKind.isStillImage(item.url.path) {
                                if let (resized, _) = ThumbnailCache.render(source: item.url, side: maxSide, fallback: true) {
                                    return (item.id, resized)
                                }
                            }
                            // Cap raw fallback files in a batch at 15 MB so one giant video never bloats memory.
                            let size = (try? item.url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
                            guard size > 0, size <= 15 * 1024 * 1024, let raw = try? Data(contentsOf: item.url) else {
                                return (item.id, nil)
                            }
                            return (item.id, raw)
                        }
                    }
                    for await (id, data) in group {
                        if let data { byID[id] = data }
                    }
                }
                var out = Data()
                for item in resolved {
                    if let data = byID[item.id] {
                        out.append(MobileSharedMedia.encodeBatchFrame(id: item.id, data: data))
                    }
                }
                return out
            }.value
            return HTTPResponse(status: 200, contentType: "application/octet-stream", body: payload)
        }
        if request.method == "GET", let model {
            if request.path == "/v1/chats" || request.path == "/v1/hubs" {
                var folders = model.sessions.compactMap(\.record.projectFolder)
                for hub in model.activeHubs {
                    for spoke in hub.spokes where spoke.kind == .project {
                        folders.append(spoke.normalizedTarget)
                    }
                }
                await CompanionProjectIconCache.shared.warm(folders)
            } else if restartParts.count == 3 && restartParts[0] == "v1" && restartParts[1] == "chats",
                      let session = session(restartParts[2]),
                      let folder = session.record.projectFolder {
                await CompanionProjectIconCache.shared.warm([folder])
            }
        }
        let response = respond(to:request)
        if response.packsPage, let page = response.fileURL {
            let packed = await Task.detached(priority: .userInitiated) { PagePacker.pack(page) }.value
            guard let packed else { return .error(404, "That file is gone.") }
            var result = response
            result.fileURL = nil
            result.body = packed
            return result
        }
        guard let source = response.thumbnailSource else { return response }
        let side = response.thumbnailSize
        let fallback = response.fallbackFile
        let resized = await Task.detached(priority: .utility) { () -> (Data, String)? in
            ThumbnailCache.render(source: source, side: side, fallback: fallback)
        }.value
        if let (data, type) = resized { return HTTPResponse(status: 200, contentType: type, body: data) }
        if fallback { return HTTPResponse(status: 200, contentType: response.contentType, body: Data(), fileURL: source) }
        return .error(404, "That image preview is unavailable.")

    }

    func respond(to request: HTTPRequest) -> HTTPResponse {
        var response: HTTPResponse
        let mutation = request.method != "GET" && request.method != "HEAD"
        if mutation, request.path != "/v1/pair", let device = authorize(request) {
            response = mutations.respond(device: device.id, request: request) {
                route(request)
            }
        } else {
            response = route(request)
        }
        response.headers.merge(mutations.headers()) { _, new in new }
        return response
    }

    private func route(_ request: HTTPRequest) -> HTTPResponse {
        let parts = request.path.split(separator: "/").map(String.init)
        guard parts.first == "v1" else { return .error(404, "Not found") }
        if request.method == "POST", parts == ["v1", "pair"] { return pair(request) }
        guard let device = authorize(request) else { return .error(401, "This iPhone isn't paired. Pair it again in the app.") }
        if let index = devices.firstIndex(where: { $0.id == device.id }) {
            devices[index].lastSeen = Date()
            if request.method == "GET", parts == ["v1", "chats"] {
                let version = AppVersion(request.headers[AppVersion.header.lowercased()]) ?? .unversioned
                if devices[index].version != version.text { devices[index].version = version.text; saveDevices() }
            }
        }
        if parts == ["v1", "push"] {
            if request.method == "DELETE" {
                clearPush(device.id)
                return .json(["ok": true])
            }
            if request.method == "POST" {
                guard var registration = try? Companion.decoder.decode(Companion.PushRegistration.self, from: request.body), registration.valid else {
                    return .error(400, "Invalid push registration.")
                }
                registration.token = registration.token.lowercased()
                registration.label = registration.label.map { String($0.prefix(60)) }
                guard let index = devices.firstIndex(where: { $0.id == device.id }) else { return .error(401, "Device revoked.") }
                devices[index].push = registration
                saveDevices()
                return .json(Companion.PushReply(ok: true, sends: MobilePush.shared.enabled))
            }
        }
        guard let model else { return .error(503, "Chatterbox is starting.") }

        switch (request.method, parts.count) {
        case ("POST", 2) where parts[1] == "model-colors":
            guard request.body.count <= 1024,
                  let incoming = try? Companion.decoder.decode(Companion.ModelColors.self, from: request.body),
                  incoming.isValid else { return .error(400, "Invalid model colors.") }
            guard let saved = MacModelColors.update(merging: incoming) else {
                return .error(503, "Couldn’t save model colors. Try again.")
            }
            return .json(saved)
        case ("GET", 2) where parts[1] == "chats":
            let modelRev = model.companionListRevision
            let viewIcons = CompanionMapper.viewIcons
            let colors = MacModelColors.update()
            let pinned = AppPreferences.defaults.stringArray(forKey: "macPinnedThreads") ?? []
            let pressure = PressureHooks.snapshot()
            let now = Date()
            let since = request.query["since"].flatMap(Int.init)
            func samePressure(_ a: Companion.Pressure?, _ b: Companion.Pressure?) -> Bool {
                guard a?.level == b?.level, a?.waiting == b?.waiting else { return false }
                if a?.level == "ok" || a == nil { return true }
                return a?.summary == b?.summary && a?.holding == b?.holding
            }
            if let cached = chatListCache,
               cached.modelRevision == modelRev,
               cached.pinned == pinned,
               cached.viewIcons == viewIcons, cached.colors == colors,
               samePressure(cached.pressure, pressure), cached.window == windowVersion,
               now.timeIntervalSince(cached.at) < 60 {
                if let since, since == cached.listRevision {
                    return .json(Companion.Unchanged(revision: cached.listRevision))
                }
                return cached.response
            }
            chatListVersion += 1
            let baseRev = max(modelRev, chatListVersion)
            let nextRev = chatListCache.map { max(baseRev, $0.listRevision + 1) } ?? max(1, baseRev)
            var list = CompanionMapper.chatList(model, viewIcons: viewIcons)
            list.modelColors = colors
            list.version = AppVersion.current.text
            list.windowVersion = windowVersion
            list.revision = nextRev
            let response = HTTPResponse.json(list)
            chatListCache = (nextRev, modelRev, pinned, viewIcons, colors, pressure, windowVersion, now, response)
            return response
        case ("GET", 2) where parts[1] == "archived":
            // The phone's Archived list: newest archived first, with ?q= words to search by.
            return .json(CompanionMapper.archived(model, query: request.query["q"] ?? ""))
        case ("GET", 3) where parts[1] == "chats":
            guard let session = session(parts[2]) else { return .error(404, "That session is gone.") }
            let since = request.query["since"].flatMap(Int.init)
            let revision = model.companionRevision(of: session.id)
            if let since, since == revision { return .json(Companion.Unchanged(revision: revision)) }
            return .json(CompanionMapper.detail(session, model: model))
        case ("DELETE", 3) where parts[1] == "chats":
            guard let session = session(parts[2]) else { return .error(404, "That session is gone.") }
            if session.record.isMainChatterboxThread { return .error(403, "The main Chatterbox thread can't be deleted.") }
            #if CHATTERBOX_HEADLESS
            do { try model.runtime.remove(session.id) }
            catch { return .error(503, "Couldn't delete the chat. Try again after reconnecting.") }
            #else
            model.delete(session)
            #endif
            return .json(["ok": true])
        case ("POST", 4) where parts[1] == "chats" && parts[3] == "retry-rate-limit":
            guard let session = session(parts[2]) else { return .error(404, "That session is gone.") }
            guard let body = try? Companion.decoder.decode(Companion.RateLimitRetry.self, from: request.body) else {
                return .error(400, "Bad retry request.")
            }
            let target: Backend = session.record.backend == .claude ? .codex : .claude
            guard let original = session.rateLimitedRequest, original.id == body.requestID,
                  body.backend == target.rawValue else {
                return .error(409, "This request is no longer waiting for a retry. Refresh the chat.")
            }
            let attachments = original.attachments ?? []
            guard attachments.allSatisfy({ FileManager.default.fileExists(atPath: $0.url.path) }) else {
                return .error(409, "An original attachment is missing. Attach it again and resend your request.")
            }
            session.setBackend(target)
            session.send(original.text, attachments: attachments)
            return .json(CompanionMapper.detail(session, model: model))
        case ("POST", 4) where parts[1] == "chats" && parts[3] == "seen":
            guard let session = session(parts[2]) else { return .error(404, "That session is gone.") }
            model.markChatSeen(session.id)
            return .json(["ok": true])
        case ("POST", 4) where parts[1] == "chats" && parts[3] == "messages":
            guard let session = session(parts[2]) else { return .error(404, "That session is gone.") }
            guard !session.isRestartingThread else { return .error(409, "This thread is reconnecting. Your message wasn't sent; try again when it's ready.") }
            guard let body = try? Companion.decoder.decode(Companion.SendRequest.self, from: request.body) else {
                return .error(400, "Bad request.")
            }
            let uploads = body.images ?? []
            if let warning = PromptUpload(bytes: uploads.reduce(0) { $0 + $1.data.count }).warning {
                return .error(413, warning)
            }
            var images: [Attachment] = []
            for upload in uploads {
                do { images.append(try Attachments.importUploadData(upload.data, name: upload.name)) } catch {
                    Attachments.remove(images)
                    return .error(400, "Couldn't read \(upload.name): \(error.localizedDescription)")
                }
            }
            guard !body.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !images.isEmpty else {
                return .error(400, "Nothing to send.")
            }
            if body.queue == true { session.enqueue(body.text, attachments: images, sendNext: body.sendNext == true) }
            else if body.now == true { session.sendNow(body.text, attachments: images) }
            else { session.send(body.text, attachments: images) }
            model.markChatSeen(session.id)
            return .json(CompanionMapper.detail(session, model: model))
        case ("POST", 2) where parts[1] == "chats":
            let body = (try? Companion.decoder.decode(Companion.NewChatRequest.self, from: request.body)) ?? .init()
            // Starting a chat from the phone leaves the Mac showing what it was (newSession).
            let session: ChatSession
            do { session = try newSession(project: body.project, studio: body.studio, hub: body.hub, spaceFolder: body.spaceFolder, backend: body.backend.flatMap(Backend.init(rawValue:))) }
            catch { return (error as? Failure)?.response ?? .error(503, "Could not save the new chat.") }
            if let id = body.preset {
                guard let preset = ModelPresets.shared.presets.first(where: { $0.id == id }) else { return .error(404, "That preset is gone.") }
                ModelPresets.shared.apply(preset, to: session)
            }
            if let settings = body.settings { CompanionMapper.apply(settings, to: session) }
            if let title = body.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty { session.setTitle(title) }
            if body.main == true, body.spaceFolder != nil {
                session.record.mainPending = true
                session.onChange?(session)
            }
            return .json(CompanionMapper.detail(session, model: model))
        case ("GET", 2) where parts[1] == "reports":
            return .json(CompanionMapper.reports(model))
        case ("POST", 3) where parts[1] == "reports":
            guard let id = UUID(uuidString: parts[2]), let change = try? Companion.decoder.decode(Companion.ReportChange.self, from: request.body) else {
                return .error(400, "Bad request.")
            }
            guard ReportLibrary.shared.set(id, pinned: change.pinned, removed: change.removed) else { return .error(404, "That doodle is gone.") }
            return .json(CompanionMapper.reports(model))
        case ("GET", 4) where parts[1] == "reports" && parts[3] == "page":
            let version = request.query["version"].map { Int($0) ?? -1 }
            guard let id = UUID(uuidString: parts[2]), let page = ReportLibrary.shared.page(id, version: version) else {
                return .error(404, "That doodle is gone.")
            }
            return HTTPResponse(status: 200, contentType: "text/html; charset=utf-8", body: Data(), fileURL: page)
        case ("GET", 2) where parts[1] == "hubs":
            return .json(CompanionMapper.hubList(model))
        case ("GET", 3) where parts[1] == "hubs" && parts[2] == "space-icon":
            guard let rawFolder = request.query["folder"], !rawFolder.isEmpty else {
                return .error(400, "Missing folder.")
            }
            let norm = RuntimePaths.normalize(rawFolder)
            let allowed = model.activeHubs.contains { hub in
                RuntimePaths.normalize(hub.folder) == norm
                    || hub.spokes.contains { $0.kind == .project && $0.normalizedTarget == norm }
            } || model.sessions.contains { $0.record.projectFolder.map(RuntimePaths.normalize) == norm }
            guard allowed, let info = CompanionProjectIconCache.shared.iconInfo(for: norm) else {
                return .error(404, "No Space icon.")
            }
            return HTTPResponse(status: 200, contentType: "image/png", body: Data(), thumbnailSource: info.url, thumbnailSize: 128)
        case ("GET", 4) where parts[1] == "hubs" && parts[3] == "context":
            guard let id = UUID(uuidString: parts[2]), let hub = model.hub(id), hub.archivedAt == nil else {
                return .error(404, "That Hub is gone.")
            }
            return .json(CompanionMapper.hubContextDocument(for: hub, spaceFolder: request.query["spaceFolder"]))
        case ("POST", 4) where parts[1] == "hubs" && parts[3] == "spaces":
            guard let id = UUID(uuidString: parts[2]), let hub = model.hub(id), hub.archivedAt == nil else {
                return .error(404, "That Hub is gone.")
            }
            guard let body = try? Companion.decoder.decode(Companion.HubSpaceCreateRequest.self, from: request.body),
                  body.name.utf8.count <= 4096, (body.role?.utf8.count ?? 0) <= 4096 else {
                return .error(400, "Bad Space request.")
            }
            let spoke: HubSpoke
            do { spoke = try model.createSpace(named: body.name, role: body.role, inHub: id) }
            catch let failure as Hub.SpaceCreationError { return .error(400, failure.message) }
            catch { return .error(503, "Couldn\u{2019}t save the new Space. Try again.") }
            let hubs = CompanionMapper.hubList(model)
            guard let space = hubs.hubs.first(where: { $0.id == id })?.spaces.first(where: { $0.id == spoke.id }) else {
                return .error(503, "The Space was made but couldn\u{2019}t be listed. Refresh Hubs.")
            }
            return .json(Companion.HubSpaceCreated(space: space, hubs: hubs))
        case ("POST", 4) where parts[1] == "hubs" && parts[3] == "context":
            guard let id = UUID(uuidString: parts[2]), let hub = model.hub(id), hub.archivedAt == nil else {
                return .error(404, "That Hub is gone.")
            }
            guard let body = try? Companion.decoder.decode(Companion.HubContextUpdateRequest.self, from: request.body) else {
                return .error(400, "Bad context update.")
            }
            guard body.content.utf8.count <= 512_000 else {
                return .error(400, "Guide is too large.")
            }
            let doc = CompanionMapper.hubContextDocument(for: hub, spaceFolder: body.spaceFolder)
            do {
                try FileManager.default.createDirectory(atPath: (doc.path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
                try body.content.write(toFile: doc.path, atomically: true, encoding: .utf8)
                return .json(Companion.HubContextDocument(title: doc.title, subtitle: doc.subtitle, path: doc.path, content: body.content))
            } catch {
                return .error(500, "Couldn't save guide: \(error.localizedDescription)")
            }
        case ("GET", 2) where parts[1] == "issues":
            // A project's issue board (plans/project-issues.md): ?chat=<any session in the project>.
            guard let chat = request.query["chat"] else { return .error(400, "Say which project's session.") }
            do { return .json(try ProjectIssueStore.shared.board(for: ProjectIssueStore.shared.project(of: .object(["chatID": .string(chat)])))) }
            catch { return failure(error) }
        case ("POST", 2) where parts[1] == "issues":
            // The board's actions, with the socket's bodies: add, update, delete, link, unlink, start.
            guard let body = try? Companion.decoder.decode(JSON.self, from: request.body) else { return .error(400, "Bad request.") }
            do { return .json(try ProjectIssueStore.shared.operation(body, agent: nil)) } catch { return failure(error) }
        case ("GET", 3) where parts[1] == "issues" && parts[2] == "attachment":
            // An issue's attached file, only from where issues keep them.
            guard let path = request.query["path"] else { return .error(400, "Say which file.") }
            let url = URL(fileURLWithPath: path).standardizedFileURL
            let kept = RuntimePaths.data.appendingPathComponent("IssueAttachments", isDirectory: true).standardizedFileURL.path + "/"
            guard url.path.hasPrefix(kept), FileManager.default.fileExists(atPath: url.path) else { return .error(404, "That file is gone.") }
            return HTTPResponse(status: 200, contentType: ProjectIssueStore.mediaType(url.pathExtension), body: Data(), fileURL: url)
        case ("GET", 2) where parts[1] == "agents":
            return .json(AgentStore.shared.snapshot())
        case ("POST", 2) where parts[1] == "agents":
            guard let body = try? Companion.decoder.decode(Companion.AgentCreateRequest.self, from: request.body) else {
                return .error(400, "Name the Agent and choose its scope.")
            }
            do { _ = try AgentStore.shared.createAgent(body) } catch { return failure(error) }
            return .json(AgentStore.shared.snapshot())
        case ("POST", 3) where parts[1] == "agents":
            guard let id = UUID(uuidString: parts[2]) else { return .error(404, "That Agent is gone.") }
            guard let body = try? Companion.decoder.decode(Companion.AgentUpdateRequest.self, from: request.body) else {
                return .error(400, "Invalid Agent changes.")
            }
            do { try AgentStore.shared.updateAgent(id, body) } catch { return failure(error) }
            return .json(AgentStore.shared.snapshot())
        case ("DELETE", 3) where parts[1] == "agents":
            guard let id = UUID(uuidString: parts[2]) else { return .error(404, "That Agent is gone.") }
            do { try AgentStore.shared.deleteAgent(id) } catch { return failure(error) }
            return .json(AgentStore.shared.snapshot())
        case ("POST", 4) where parts[1] == "agents" && parts[3] == "run":
            guard let id = UUID(uuidString: parts[2]) else { return .error(404, "That Agent is gone.") }
            let jsonBody = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any]
            let automationID = (jsonBody?["automationID"] as? String).flatMap(UUID.init(uuidString:))
            let skillID = jsonBody?["skillID"] as? String
            do { try AgentStore.shared.runAgent(id, automationID: automationID, skillID: skillID) } catch { return failure(error) }
            return .json(AgentStore.shared.snapshot())
        case ("GET", 2) where parts[1] == "skills":
            let skills = SkillCatalog.list().map {
                Companion.SkillSummary(id: $0.id, name: $0.name, description: $0.description, categories: $0.categories)
            }
            return .json(skills)
        case ("POST", 5) where parts[1] == "agents" && parts[3] == "watchers" && parts[4] == "check":
            guard let id = UUID(uuidString: parts[2]) else { return .error(404, "That Agent is gone.") }
            let watcherID = (try? JSONSerialization.jsonObject(with: request.body) as? [String: Any])?["watcherID"]
                .flatMap { $0 as? String }.flatMap(UUID.init(uuidString:))
            do { try AgentStore.shared.checkAgentWatchers(id, watcherID: watcherID) } catch { return failure(error) }
            return .json(AgentStore.shared.snapshot())
        case ("GET", 4) where parts[1] == "agents" && parts[3] == "memory":
            guard let id = UUID(uuidString: parts[2]) else { return .error(404, "That Agent is gone.") }
            do { return .json(try AgentStore.shared.agentMemory(id)) } catch { return failure(error) }
        case ("POST", 4) where parts[1] == "agents" && parts[3] == "memory":
            guard let id = UUID(uuidString: parts[2]) else { return .error(404, "That Agent is gone.") }
            guard let body = try? Companion.decoder.decode(Companion.AgentMemoryWriteRequest.self, from: request.body) else {
                return .error(400, "Give path and content.")
            }
            do { return .json(try AgentStore.shared.writeAgentMemory(id, path: body.path, content: body.content)) } catch { return failure(error) }
        case ("GET", 4) where parts[1] == "agents" && parts[3] == "avatar":
            guard let id = UUID(uuidString: parts[2]) else { return .error(404, "That Agent is gone.") }
            do {
                guard let data = try AgentStore.shared.agentAvatar(id) else { return .error(404, "No profile picture.") }
                return HTTPResponse(status: 200, contentType: "image/png", body: data)
            } catch { return failure(error) }
        case ("POST", 4) where parts[1] == "agents" && parts[3] == "avatar":
            guard let id = UUID(uuidString: parts[2]) else { return .error(404, "That Agent is gone.") }
            guard let body = try? Companion.decoder.decode(Companion.AgentAvatarRequest.self, from: request.body) else {
                return .error(400, "Give image data.")
            }
            do { try AgentStore.shared.setAgentAvatar(id, data: body.data) } catch { return failure(error) }
            return .json(AgentStore.shared.snapshot())
        case ("DELETE", 4) where parts[1] == "agents" && parts[3] == "avatar":
            guard let id = UUID(uuidString: parts[2]) else { return .error(404, "That Agent is gone.") }
            do { try AgentStore.shared.deleteAgentAvatar(id) } catch { return failure(error) }
            return .json(AgentStore.shared.snapshot())
        case ("GET", 4) where parts[1] == "chats" && parts[3] == "work":
            guard let session = session(parts[2]) else { return .error(404, "That session is gone.") }
            let front = session.record.workOf.flatMap { id in model.sessions.first { $0.id == id } } ?? session
            return .json(front.record.agentID == nil ? WorkThreadStore.shared.workThreads(of: front) : [])
        case ("POST", 4) where parts[1] == "chats" && parts[3] == "work":
            // Start a work thread (plans/work-threads.md): you stay in the front thread.
            guard let session = session(parts[2]) else { return .error(404, "That session is gone.") }
            guard let body = try? Companion.decoder.decode(Companion.WorkStartRequest.self, from: request.body) else {
                return .error(400, "Name the work thread and give it a brief.")
            }
            do { return .json(CompanionMapper.detail(try WorkThreadStore.shared.startWork(from: session, body, source: "you"), model: model)) }
            catch { return failure(error) }
        case ("GET", 2) where parts[1] == "automations":
            return .json(CompanionMapper.automations(model))
        case ("POST", 3) where parts[1] == "automations":
            guard let id = UUID(uuidString: parts[2]) else { return .error(404, "That automation is gone.") }
            guard let body = try? Companion.decoder.decode(Companion.AutomationEdit.self, from: request.body) else { return .error(400, "Bad change.") }
            do { return .json(try editAutomation(id, body)) } catch { return failure(error) }
        case ("POST", 4) where parts[1] == "automations" && parts[3] == "session":
            guard let id = UUID(uuidString: parts[2]) else { return .error(404, "That automation is gone.") }
            #if CHATTERBOX_HEADLESS
            guard let automation = ProjectAutomations.load().first(where: { $0.id == id }) else { return .error(404, "That automation is gone.") }
            guard let runner = AutomationRunner.shared else { return .error(503, "Automations aren't running yet.") }
            do { return .json(["threadID": try runner.reportSession(for: automation).id.uuidString]) } catch { return failure(error) }
            #else
            return .error(503, "Automations need the background service.")
            #endif
        case ("POST", 4) where parts[1] == "automations" && parts[3] == "run":
            guard let id = UUID(uuidString: parts[2]) else { return .error(404, "That automation is gone.") }
            do { return .json(CompanionMapper.detail(try runAutomation(id), model: model)) } catch { return failure(error) }
        case ("GET", 2) where parts[1] == "new-chat-options":
            // What a new chat would start with, given the picks so far: nothing is created.
            let picks = Companion.SettingsRequest(backend: request.query["backend"], model: request.query["model"],
                                                  effort: request.query["effort"], mode: request.query["mode"],
                                                  preset: request.query["preset"].flatMap(UUID.init(uuidString:)),
                                                  fastMode: request.query["fastMode"].map { $0 == "true" },
                                                  openModel: request.query["openModel"],
                                                  bedrockModel: request.query["bedrockModel"])
            // A project's: as its new Sidechat would start.
            let project = request.query["project"].flatMap(UUID.init(uuidString:)).flatMap { id in
                model.sessions.first { $0.id == id && $0.record.archivedAt == nil && $0.record.projectFolder != nil }
            }
            // chat=<id>: as that session would be with the picks (the Desk's Continue); nothing changes.
            if let chat = request.query["chat"] {
                guard let session = session(chat) else { return .error(404, "That session is gone.") }
                return .json(CompanionMapper.options(CompanionMapper.draftChat(picks, like: session)))
            }
            return .json(CompanionMapper.options(CompanionMapper.draftChat(picks, studio: request.query["studio"].flatMap(UUID.init(uuidString:)).flatMap(model.studio),
                                                                           project: project)))
        case ("GET", 2) where parts[1] == "presets":
            return .json(ModelPresets.shared.presets.map {
                Companion.PresetInfo(id: $0.id, nickname: nil, title: $0.title, backend: $0.backend.rawValue, summary: ModelPresets.summary($0))
            })
        case ("POST", 4) where parts[1] == "chats" && parts[3] == "settings":
            guard let session = session(parts[2]) else { return .error(404, "That session is gone.") }
            guard !session.isRestartingThread else { return .error(409, "This thread is reconnecting. Try changing its settings when it's ready.") }
            guard let body = try? Companion.decoder.decode(Companion.SettingsRequest.self, from: request.body) else { return .error(400, "Bad settings.") }
            CompanionMapper.apply(body, to: session)
            return .json(CompanionMapper.detail(session, model: model))
        case ("POST", 4) where parts[1] == "chats" && parts[3] == "rename":
            guard let session = session(parts[2]) else { return .error(404, "That session is gone.") }
            guard let body = try? Companion.decoder.decode(Companion.RenameRequest.self, from: request.body) else { return .error(400, "Bad name.") }
            session.setTitle(body.title)
            return .json(CompanionMapper.detail(session, model: model))
        case ("GET", 2) where parts[1] == "displays":
            return .json(CompanionMapper.displays())
        case ("GET", 2) where parts[1] == "usage":
            return usageResponse(refresh: request.query["refresh"] == "1")
        case ("GET", 2) where parts[1] == "pressure":
            // How hard the Mac is working, and what's held back (PressureMonitor); 404 where nothing monitors.
            guard let pressure = PressureHooks.snapshot() else { return .error(404, "Nothing is watching the Mac's load here.") }
            return .json(pressure)
        case ("GET", 2) where parts[1] == "secrets":
            try? SecretVault.shared.reload()
            return secretsResponse(model: model)
        case ("POST", 2) where parts[1] == "secrets":
            return saveSecret(request, model: model)
        case ("DELETE", 3) where parts[1] == "secrets":
            return deleteSecret(parts[2], model: model)
        case ("POST", 5) where parts[1] == "chats" && parts[3] == "work" && parts[4] == "start-now":
            // A work thread waiting while the Mac is under pressure: start it anyway.
            guard let session = session(parts[2]) else { return .error(404, "That session is gone.") }
            guard session.record.pressureHold != nil else { return .error(409, "That work thread isn't waiting.") }
            session.startHeldNow()
            return .json(CompanionMapper.detail(session, model: model))
        case ("POST", 4) where parts[1] == "chats" && parts[3] == "pin":
            guard let session = session(parts[2]) else { return .error(404, "That session is gone.") }
            guard let body = try? Companion.decoder.decode(Companion.PinRequest.self, from: request.body) else { return .error(400, "Bad pin.") }
            model.setPinned(session, body.pinned)
            return .json(CompanionMapper.detail(session, model: model))
        case ("POST", 4) where parts[1] == "chats" && parts[3] == "brief":
            guard let session = session(parts[2]) else { return .error(404, "That session is gone.") }
            guard let body = try? Companion.decoder.decode(Companion.BriefRequest.self, from: request.body) else { return .error(400, "Bad brief.") }
            session.setBrief(body.brief)
            return .json(CompanionMapper.detail(session, model: model))
        case ("POST", 5) where parts[1] == "chats" && parts[3] == "items":
            guard let session = session(parts[2]) else { return .error(404, "That session is gone.") }
            guard let itemID = UUID(uuidString: parts[4]),
                  let body = try? Companion.decoder.decode(Companion.EditItemRequest.self, from: request.body) else { return .error(400, "Bad item edit.") }
            session.updateItemText(itemID, text: body.text)
            return .json(CompanionMapper.detail(session, model: model))
        case ("GET", 4) where parts[1] == "chats" && parts[3] == "organization":
            guard let session = session(parts[2]) else { return .error(404, "That session is gone.") }
            guard ChatPromotion.eligible(session) else { return .error(409, "Only ordinary, unarchived sessions can be promoted.") }
            return .json(Companion.PromotionOptions(currentFolder: session.workingFolder,
                studios: model.activeStudios
                    .map { .init(id: $0.id, name: $0.name, folder: $0.folder) }))
        case ("POST", 4) where parts[1] == "chats" && parts[3] == "promote":
            guard let session = session(parts[2]) else { return .error(404, "That session is gone.") }
            guard let body = try? Companion.decoder.decode(Companion.PromotionRequest.self, from: request.body) else { return .error(400, "Choose a Studio or Project destination.") }
            #if CHATTERBOX_HEADLESS
            do { try model.runtime.promote(session, using: body) }
            catch { return .error(409, error.localizedDescription) }
            return .json(CompanionMapper.detail(session, model: model))
            #else
            return .error(503, "Promotion requires the updated Chatterbox background service.")
            #endif
        case ("POST", 4) where parts[1] == "chats" && (parts[3] == "archive" || parts[3] == "unarchive"):
            guard let session = session(parts[2]) else { return .error(404, "That session is gone.") }
            if parts[3] == "archive", session.record.isMainChatterboxThread {
                return .error(403, "The main Chatterbox thread can't be archived.")
            }
            let shown = model.selectedID
            if parts[3] == "archive" { model.archive(session) } else { session.setArchived(false) }
            if let shown, shown != session.id, model.sessions.contains(where: { $0.id == shown }) { model.selectedID = shown }
            return .json(CompanionMapper.detail(session, model: model))
        case ("POST", 4) where parts[1] == "chats" && (parts[3] == "main" || parts[3] == "fresh"):
            guard let session = session(parts[2]) else { return .error(404, "That session is gone.") }
            #if CHATTERBOX_HEADLESS
            do {
                if parts[3] == "main" {
                    guard let body = try? Companion.decoder.decode(Companion.MainThreadRequest.self, from: request.body) else { return .error(400, "Bad request.") }
                    try model.setMain(session, body.main)
                } else {
                    let body = (try? Companion.decoder.decode(Companion.FreshStartRequest.self, from: request.body)) ?? .init()
                    if body.cancel == true { model.cancelFresh(session) } else { try model.startFresh(session, anyway: body.anyway == true) }
                }
            } catch { return .error(409, error.localizedDescription) }
            return .json(CompanionMapper.detail(session, model: model))
            #else
            return .error(503, "Main threads need the updated Chatterbox background service.")
            #endif
        case ("POST", 4) where parts[1] == "chats" && parts[3] == "sidequest":
            guard let session = session(parts[2]), !session.isSidequest, session.record.archivedAt == nil else { return .error(404, "That session is gone.") }
            guard let body = try? Companion.decoder.decode(Companion.SidequestRequest.self, from: request.body),
                  !body.task.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .error(400, "Say what the sidequest should do.") }
            let shown = model.selectedID
            #if CHATTERBOX_HEADLESS
            let quest: ChatSession
            do { quest = try model.newSidequest(of: session, task: body.task) } catch { return .error(503, "Couldn't start the sidequest.") }
            #else
            model.newSidequest(of: session, task: body.task)
            let quest = session
            #endif
            if let shown { model.selectedID = shown }
            return .json(CompanionMapper.detail(quest, model: model))
        case ("POST", 4) where parts[1] == "chats" && parts[3] == "fork":
            guard let session = session(parts[2]) else { return .error(404, "That session is gone.") }
            let shown = model.selectedID
            guard let fork = model.fork(session) else { return .error(409, "This session can't be forked right now.") }
            if let shown { model.selectedID = shown }
            return .json(CompanionMapper.detail(fork, model: model))
        case ("POST", 4) where parts[1] == "chats" && parts[3] == "clear-gemini-media":
            guard let session = session(parts[2]) else { return .error(404, "That session is gone.") }
            guard session.record.backend == .gemini else { return .error(409, "This thread isn't using Gemini.") }
            guard !session.isRunning else { return .error(409, "Wait for the current reply to finish before clearing Gemini media.") }
            session.clearGeminiMedia()
            return .json(CompanionMapper.detail(session, model: model))
        case ("POST", 4) where parts[1] == "chats" && parts[3] == "sidechat":
            guard let session = session(parts[2]) else { return .error(404, "That session is gone.") }
            let shown = model.selectedID
            #if CHATTERBOX_HEADLESS
            let sidechat: ChatSession
            do { sidechat = try model.newSidechat(of: session) } catch { return .error(503, "Couldn't start the sidechat.") }
            #else
            let sidechat = model.newSidechat(of: session)
            #endif
            if let shown { model.selectedID = shown }
            return .json(CompanionMapper.detail(sidechat, model: model))
        case ("POST", 4) where parts[1] == "pins" && parts[3] == "open":
            guard let id = UUID(uuidString: parts[2]), let pin = PinStore.shared.pins.first(where: { $0.id == id }) else {
                return .error(404, "That pin is gone.")
            }
            // Opens on the Mac's screen, as clicking it there would.
            PinStore.shared.open(pin)
            return .json(Companion.Unchanged(unchanged: false, revision: 0))
        case ("POST", 4) where parts[1] == "studios" && parts[3] == "instructions":
            guard let id = UUID(uuidString: parts[2]), model.studio(id) != nil else { return .error(404, "That Studio is gone.") }
            guard let body = try? Companion.decoder.decode(Companion.InstructionsRequest.self, from: request.body) else { return .error(400, "Bad request.") }
            model.setInstructions(body.text, forStudio: id)
            return .json(CompanionMapper.chatList(model))
        case ("POST", 4) where parts[1] == "chats" && parts[3] == "stop":
            guard let session = session(parts[2]) else { return .error(404, "That session is gone.") }
            if session.canStop { session.interrupt() }
            return .json(CompanionMapper.detail(session, model: model))
        case ("POST", 5) where parts[1] == "chats" && parts[3] == "approvals":
            guard let session = session(parts[2]), let itemID = UUID(uuidString: parts[4]) else { return .error(404, "That session is gone.") }
            guard let body = try? Companion.decoder.decode(Companion.DecisionRequest.self, from: request.body),
                  let decision = DisplayItem.ApprovalState(rawValue: body.decision),
                  [.approved, .approvedForSession, .denied].contains(decision) else { return .error(400, "Bad decision.") }
            session.ensureHistory()
            guard session.items.contains(where: { $0.id == itemID && $0.approvalState == .pending }) else {
                return .error(409, "That was already answered.")
            }
            session.resolveApproval(itemID, decision)
            model.markChatSeen(session.id)
            return .json(CompanionMapper.detail(session, model: model))
        case ("POST", 5) where parts[1] == "chats" && parts[3] == "answers":
            guard let session = session(parts[2]), let itemID = UUID(uuidString: parts[4]) else { return .error(404, "That session is gone.") }
            guard let body = try? Companion.decoder.decode(Companion.AnswersRequest.self, from: request.body) else { return .error(400, "Bad answers.") }
            session.ensureHistory()
            // The session arbitrates simultaneous answers. A second device gets
            // the current card state even if the first has already submitted.
            guard session.items.contains(where: { $0.id == itemID && ($0.asyncQuestion != nil || $0.approvalState == .pending) }) else {
                return .error(409, "Those questions were already answered.")
            }
            session.answerQuestions(itemID, answers: body.answers)
            model.markChatSeen(session.id)
            return .json(CompanionMapper.detail(session, model: model))
        case ("POST", 6) where parts[1] == "chats" && parts[3] == "queued" && parts[5] == "now":
            guard let session = session(parts[2]), let itemID = UUID(uuidString: parts[4]) else { return .error(404, "That session is gone.") }
            guard !session.isRestartingThread else { return .error(409, "This thread is reconnecting. That message wasn't sent; try again when it's ready.") }
            session.sendQueuedNow(itemID)
            return .json(CompanionMapper.detail(session, model: model))
        case ("POST", 6) where parts[1] == "chats" && parts[3] == "queued" && parts[5] == "next":
            guard let session = session(parts[2]), let itemID = UUID(uuidString: parts[4]) else { return .error(404, "That session is gone.") }
            guard !session.isRestartingThread else { return .error(409, "This thread is reconnecting. That message wasn't updated; try again when it's ready.") }
            session.toggleSendNext(itemID)
            return .json(CompanionMapper.detail(session, model: model))
        case ("DELETE", 5) where parts[1] == "chats" && parts[3] == "queued":
            guard let session = session(parts[2]), let itemID = UUID(uuidString: parts[4]) else { return .error(404, "That session is gone.") }
            session.removeQueued(itemID)
            return .json(CompanionMapper.detail(session, model: model))
        case ("POST", 5) where parts[1] == "chats" && parts[3] == "queued" && parts[4] == "auto-resume":
            guard let session = session(parts[2]) else { return .error(404, "That session is gone.") }
            guard !session.isRestartingThread else { return .error(409, "This thread is reconnecting. Try again when it's ready.") }
            guard let body = try? Companion.decoder.decode(Companion.AutoResumeRequest.self, from: request.body) else { return .error(400, "Bad auto-resume setting.") }
            session.setAutoResumeQueued(body.enabled)
            return .json(CompanionMapper.detail(session, model: model))
        case ("POST", 5) where parts[1] == "chats" && parts[3] == "queued" && parts[4] == "select-all":
            guard let session = session(parts[2]) else { return .error(404, "That session is gone.") }
            guard !session.isRestartingThread else { return .error(409, "This thread is reconnecting. Try again when it's ready.") }
            guard let body = try? Companion.decoder.decode(Companion.QueuedSelectAllRequest.self, from: request.body) else { return .error(400, "Bad queued selection.") }
            session.setAllQueuedAutoSend(body.selected)
            return .json(CompanionMapper.detail(session, model: model))
        case ("POST", 5) where parts[1] == "chats" && parts[3] == "queued" && parts[4] == "reorder":
            guard let session = session(parts[2]) else { return .error(404, "That session is gone.") }
            guard !session.isRestartingThread else { return .error(409, "This thread is reconnecting. Try again when it's ready.") }
            guard let body = try? Companion.decoder.decode(Companion.QueuedReorderRequest.self, from: request.body) else { return .error(400, "Bad queued order.") }
            session.reorderQueued(body.itemIDs)
            return .json(CompanionMapper.detail(session, model: model))
        case ("POST", 5) where parts[1] == "chats" && parts[3] == "queued" && parts[4] == "send-all":
            guard let session = session(parts[2]) else { return .error(404, "That session is gone.") }
            guard !session.isRestartingThread else { return .error(409, "This thread is reconnecting. Try again when it's ready.") }
            session.sendAllQueued()
            return .json(CompanionMapper.detail(session, model: model))
        case ("DELETE", 4) where parts[1] == "chats" && parts[3] == "queued":
            guard let session = session(parts[2]) else { return .error(404, "That session is gone.") }
            session.clearAllQueued()
            return .json(CompanionMapper.detail(session, model: model))
        case ("GET", 2) where parts[1] == "addresses":
            #if CHATTERBOX_RELAY && CHATTERBOX_HEADLESS
            if request.fromGateway, let remote = DevRelay.shared.internetRoute {
                return .json(Companion.Addresses(addresses: Self.addresses + [remote]))
            }
            #endif
            return .json(Companion.Addresses(addresses: Self.addresses))
        case ("GET", 5) where parts[1] == "chats" && parts[3] == "thumbnail":
            guard let session = session(parts[2]), let id = UUID(uuidString: parts[4]),
                  let url = session.latestThumbnailURL(), ChatSession.mediaID(url.path) == id else {
                return .error(404, "That image preview is gone.")
            }
            return HTTPResponse(status: 200, contentType: "image/jpeg", body: Data(), thumbnailSource: url)
        case ("GET", 4) where parts[1] == "chats" && parts[3] == "project-icon":
            guard let session = session(parts[2]),
                  let info = CompanionProjectIconCache.shared.iconInfo(for: session.record.projectFolder) else {
                return .error(404, "No project icon.")
            }
            return HTTPResponse(status: 200, contentType: "image/png", body: Data(), thumbnailSource: info.url, thumbnailSize: 128)
        case ("GET", 5) where parts[1] == "chats" && parts[3] == "files":
            guard let session = session(parts[2]), let fileID = UUID(uuidString: parts[4]) else { return .error(404, "That file is gone.") }
            session.ensureHistory()
            // ?max=1200: a still image at most that many pixels on its longer side, for showing in
            // the chat; the original comes without it (viewing full screen, marking up, saving).
            let maxSide = request.query["max"].flatMap(Int.init).map { min(4096, max(200, $0)) }
            func send(_ url: URL, type: String) -> HTTPResponse {
                // A .gltf goes with the files it points to folded in: the phone gets only this one.
                if url.pathExtension.lowercased() == "gltf", let data = MediaKind.selfContainedModel(url) {
                    return HTTPResponse(status: 200, contentType: "model/gltf+json", body: data)
                }
                if let maxSide, MediaKind.isStillImage(url.path) {
                    return HTTPResponse(status: 200, contentType: type, body: Data(), thumbnailSource: url, thumbnailSize: maxSide, fallbackFile: true)
                }
                return HTTPResponse(status: 200, contentType: type, body: Data(), fileURL: url, packsPage: PagePacker.isPage(url))
            }
            if let file = session.allAttachments.first(where: { $0.id == fileID }) { return send(file.url, type: file.mediaType) }
            // A file a reply points to: found once, then remembered (see referencedFile).
            if let url = referencedFile(fileID, in: session) {
                return send(url, type: url.pathExtension.lowercased() == "pdf" ? "application/pdf" : "application/octet-stream")
            }
            return .error(404, "That file is gone.")
        default:
            return .error(404, "Not found")
        }
    }

    /// Each chat's files its replies point to, by the id the phone asks for. Scanned
    /// incrementally on append and bounded to 50 recent sessions so RAM stays flat.
    private struct ReferencedFilesEntry {
        var key: String
        var workingFolder: String?
        var scannedCount: Int
        var scannedLastID: UUID?
        var files: [UUID: URL]
        var accessOrder: Int
    }
    private var referencedFiles: [UUID: ReferencedFilesEntry] = [:]
    private var referencedFilesAccessTick = 0
    private static let referencedFilesLimit = 50
    private func referencedFile(_ id: UUID, in session: ChatSession) -> URL? {
        let items = session.items
        let folder = session.workingFolder
        let key = "\(items.count)|\(items.last?.id.uuidString ?? "")|\(items.last?.phase.rawValue ?? "")|\(folder)|\(items.last?.made?.count ?? 0)"
        referencedFilesAccessTick += 1
        if var cached = referencedFiles[session.id], cached.key == key {
            cached.accessOrder = referencedFilesAccessTick
            referencedFiles[session.id] = cached
            return cached.files[id]
        }
        var files: [UUID: URL] = [:]
        var startIndex = 0
        if let cached = referencedFiles[session.id],
           cached.workingFolder == folder,
           items.count >= cached.scannedCount,
           (cached.scannedCount == 0 || (cached.scannedCount <= items.count && items[cached.scannedCount - 1].id == cached.scannedLastID)) {
            files = cached.files
            // Re-scan from the previously last item in case it just finished streaming or added `made`.
            startIndex = max(0, cached.scannedCount - 1)
        }
        for index in startIndex..<items.count {
            let item = items[index]
            guard item.kind == .assistant else { continue }
            let made = ChatSession.madeFiles(item, folder: folder)
            for url in ChatSession.referencedMedia(in: item.text, folder: folder) + ChatSession.referencedImages(in: item.text, folder: folder) + CompanionDocuments.referenced(in: item.text, folder: folder)
                + made.images + made.media + made.documents {
                files[ChatSession.mediaID(url.path)] = url
            }
        }
        referencedFiles[session.id] = ReferencedFilesEntry(
            key: key, workingFolder: folder, scannedCount: items.count,
            scannedLastID: items.last?.id, files: files, accessOrder: referencedFilesAccessTick
        )
        if referencedFiles.count > Self.referencedFilesLimit {
            if let oldest = referencedFiles.min(by: { $0.value.accessOrder < $1.value.accessOrder })?.key {
                referencedFiles.removeValue(forKey: oldest)
            }
        }
        return files[id]
    }

    /// The usage the phone shows: the limits the agents last reported here and the accounts
    /// they're signed in to.
    private func usageResponse(refresh: Bool) -> HTTPResponse {
        func windows(_ list: [UsageWindow]) -> [Companion.Usage.Window] {
            list.map { .init(label: $0.label, fraction: $0.utilization, resetsAt: $0.resetsAt,
                             perHour: $0.burn?.perHour, runsOutAt: $0.burn?.runsOutAt, runsOutBeforeReset: $0.burn?.beforeReset) }
        }
        if refresh || ClaudeModels.shared.accountEmail == nil {
            Task { _ = await ClaudeModels.shared.refreshAccount(force: refresh) }
        }
        GeminiUsage.shared.refreshIfStale()
        return .json(Companion.Usage(claude: windows(UsageLimits.shared.claude), codex: windows(UsageLimits.shared.codex),
                                     gemini: UsageLimits.shared.gemini.isEmpty ? nil : windows(UsageLimits.shared.gemini),
                                     claudeAccount: ClaudeModels.shared.accountEmail, claudePlan: ClaudeModels.shared.plan,
                                     geminiAccount: GeminiSignIn.email, codexSignedIn: ChatSession.codexHasChatGPTSignIn))
    }

    /// Secrets metadata for the phone: names, variables, scopes, and whether the service can read
    /// each value. Secret values are never sent over the wire.
    private func secretsResponse(model: AppModel) -> HTTPResponse {
        let vault = SecretVault.shared
        let items = vault.entries.map { entry in
            Companion.SecretItem(id: entry.id, name: entry.name, variable: entry.variable, note: entry.note,
                                 username: entry.username, projects: entry.projects, studios: entry.studios,
                                 hasValue: vault.hasValue(entry), created: entry.created)
        }
        var seenFolders: Set<String> = []
        let projects = model.sidebarProjects.compactMap { session -> Companion.SecretsResponse.ProjectOption? in
            guard let folder = session.record.projectFolder, seenFolders.insert(folder).inserted else { return nil }
            return .init(name: session.projectName, folder: folder)
        }
        let studios = model.activeStudios
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            .map { Companion.SecretsResponse.StudioOption(id: $0.id, name: $0.name) }
        return .json(Companion.SecretsResponse(secrets: items, projects: projects, studios: studios))
    }

    private func saveSecret(_ request: HTTPRequest, model: AppModel) -> HTTPResponse {
        guard let body = try? Companion.decoder.decode(Companion.SecretSaveRequest.self, from: request.body) else {
            return .error(400, "Bad secret request.")
        }
        let vault = SecretVault.shared
        try? vault.reload()
        let name = body.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let variable = body.variable.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let note = body.note.trimmingCharacters(in: .whitespacesAndNewlines)
        let username = body.username.trimmingCharacters(in: .whitespacesAndNewlines)
        let value = body.value?.isEmpty == true ? nil : body.value
        guard !name.isEmpty else { return .error(400, "Enter a name for this secret.") }
        guard SecretEntry.isValidVariable(variable) else {
            return .error(400, "Variable names use uppercase letters, digits, and underscores, starting with a letter.")
        }
        if vault.entries.contains(where: { $0.id != body.id && $0.variable.caseInsensitiveCompare(variable) == .orderedSame }) {
            return .error(409, "A secret named $\(variable) already exists.")
        }
        var seenProjects: Set<String> = []
        let projects = body.projects.filter { !$0.isEmpty && seenProjects.insert($0).inserted }
        var seenStudios: Set<UUID> = []
        let studios = body.studios.filter { seenStudios.insert($0).inserted }
        let entry: SecretEntry
        if let id = body.id {
            guard let existing = vault.entries.first(where: { $0.id == id }) else {
                return .error(404, "That secret is gone.")
            }
            entry = SecretEntry(id: existing.id, name: name, variable: variable, note: note,
                                username: username, projects: projects, studios: studios, created: existing.created)
        } else {
            guard value != nil else { return .error(400, "Enter a value for this secret.") }
            entry = SecretEntry(name: name, variable: variable, note: note,
                                username: username, projects: projects, studios: studios)
        }
        do {
            try vault.save(entry, value: value)
        } catch {
            return .error(500, error.localizedDescription)
        }
        for session in model.sessions where session.record.backend == .claude {
            session.restartClaudeForNewTools()
        }
        return secretsResponse(model: model)
    }

    private func deleteSecret(_ rawID: String, model: AppModel) -> HTTPResponse {
        let vault = SecretVault.shared
        try? vault.reload()
        guard let id = UUID(uuidString: rawID),
              let entry = vault.entries.first(where: { $0.id == id }) else {
            return .error(404, "That secret is gone.")
        }
        vault.remove(entry)
        for session in model.sessions where session.record.backend == .claude {
            session.restartClaudeForNewTools()
        }
        return secretsResponse(model: model)
    }

    private func session(_ id: String) -> ChatSession? {
        guard let uuid = UUID(uuidString: id) else { return nil }
        return model?.sessions.first { $0.id == uuid }
    }

    private func failure(_ error: Error) -> HTTPResponse {
        (error as? Failure)?.response ?? .error(503, error.localizedDescription)
    }

    /// Why a request couldn't be done, as the phone is told.
    struct Failure: LocalizedError {
        var status: Int
        var message: String
        var errorDescription: String? { message }
        var response: HTTPResponse { .error(status, message) }
    }

    /// A new session: a Sidechat of a project's session, a thread in a Hub/Space, a chat in a Studio, or one on its own.
    /// The Mac keeps showing what it was. New chats from the phone and the Desk start here.
    func newSession(project: UUID?, studio: UUID?, hub: UUID? = nil, spaceFolder: String? = nil, backend: Backend?) throws -> ChatSession {
        guard let model else { throw Failure(status: 503, message: "Chatterbox is starting.") }
        let shown = model.selectedID
        defer { if let shown, model.sessions.contains(where: { $0.id == shown }) { model.selectedID = shown } }
        let saveFailed = Failure(status: 503, message: "Could not save the new chat.")
        if let parentID = project {
            guard let parent = model.sessions.first(where: { $0.id == parentID }), parent.record.archivedAt == nil else {
                throw Failure(status: 404, message: "That project's session is gone.")
            }
            #if CHATTERBOX_HEADLESS
            do{return try model.newSidechat(of:parent)}catch{throw saveFailed}
            #else
            return model.newSidechat(of: parent)
            #endif
        } else if let hubID = hub {
            guard let targetHub = model.hub(hubID), targetHub.archivedAt == nil else {
                throw Failure(status: 404, message: "That Hub is gone.")
            }
            #if CHATTERBOX_HEADLESS
            do { return try model.newChat(in: targetHub, spaceFolder: spaceFolder, backend: backend) } catch { throw saveFailed }
            #else
            return model.newChat(in: targetHub, spaceFolder: spaceFolder, backend: backend)
            #endif
        } else if let id = studio {
            guard let studio = model.studio(id), studio.archivedAt == nil else { throw Failure(status: 404, message: "That Studio is gone.") }
            #if CHATTERBOX_HEADLESS
            do{return try model.newChat(in:studio,backend:backend)}catch{throw saveFailed}
            #else
            return model.newChat(in: studio, backend: backend)
            #endif
        } else {
            #if CHATTERBOX_HEADLESS
            do{return try model.newChat(backend:backend)}catch{throw saveFailed}
            #else
            return model.newChat(backend: backend)
            #endif
        }
    }

    // MARK: - Automations

    /// Changes a routine from the phone: every day of it, saved where the Mac's runner and its
    /// Automations screens read them. The app is told, so it doesn't save over the change.
    func editAutomation(_ id: UUID, _ change: Companion.AutomationEdit) throws -> Companion.AutomationRoutine {
        guard let model else { throw Failure(status: 503, message: "Chatterbox is starting.") }
        var change = change
        change.title = change.title?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard change.title?.isEmpty != true else { throw Failure(status: 400, message: "Give the automation a name.") }
        guard (change.instructions?.count ?? 0) <= 100_000 else { throw Failure(status: 400, message: "Those instructions are too long.") }
        if let days = change.days, days.isEmpty || !days.allSatisfy((1...7).contains) {
            throw Failure(status: 400, message: "Pick at least one day.")
        }
        guard (0...23).contains(change.hour ?? 0), (0...59).contains(change.minute ?? 0) else { throw Failure(status: 400, message: "That isn't a time.") }
        guard change.agent.map({ Backend(rawValue: $0) != nil }) ?? true else { throw Failure(status: 400, message: "Pick Claude or Codex.") }
        var all = ProjectAutomations.load()
        // The agent it already has isn't a change: its model and effort stay.
        if let agent = change.agent, let routine = ProjectAutomations.routines(in: all).first(where: { $0.contains { $0.id == id } }),
           CompanionMapper.agent(of: routine[0], model: model) == agent { change.agent = nil }
        guard let ids = ProjectAutomations.edit(id, change, in: &all) else { throw Failure(status: 404, message: "That automation is gone.") }
        do { try ProjectAutomations.save(all) } catch { throw Failure(status: 503, message: "Couldn't save the automation: \(error.localizedDescription)") }
        model.automationsChanged()
        guard let routine = ProjectAutomations.routines(in: all).first(where: { $0.contains { ids.contains($0.id) } }) else {
            throw Failure(status: 404, message: "That automation is gone.")
        }
        return CompanionMapper.routine(routine, state: ProjectAutomations.loadState(), model: model)
    }

    /// Runs a routine now, as Run Now on the Mac does, in a new session reporting to its
    /// project's. The day that ran last is the one run, so a run of it still going is left alone.
    func runAutomation(_ id: UUID) throws -> ChatSession {
        guard let model else { throw Failure(status: 503, message: "Chatterbox is starting.") }
        guard let routine = ProjectAutomations.routines(in: ProjectAutomations.load()).first(where: { $0.contains { $0.id == id } }) else {
            throw Failure(status: 404, message: "That automation is gone.")
        }
        #if CHATTERBOX_HEADLESS
        guard let runner = AutomationRunner.shared else { throw Failure(status: 503, message: "Automations aren't running yet.") }
        let state = ProjectAutomations.loadState()
        let latest = routine.max { (state[$0.id.uuidString]?.lastRun ?? .distantPast) < (state[$1.id.uuidString]?.lastRun ?? .distantPast) } ?? routine[0]
        let thread: UUID
        do { thread = try runner.run(latest, manual: true) } catch { throw Failure(status: 409, message: error.localizedDescription) }
        model.automationsChanged()
        guard let run = model.sessions.first(where: { $0.id == thread }) else { throw Failure(status: 503, message: "The run started, but its session isn't there.") }
        return run
        #else
        throw Failure(status: 503, message: "Automations run in Chatterbox's background service, which isn't running.")
        #endif
    }

    private func pair(_ request: HTTPRequest) -> HTTPResponse {
        guard isEnabled else { return .error(403, "The iPhone app is turned off in Chatterbox's Settings.") }
        guard let body = try? Companion.decoder.decode(Companion.PairRequest.self, from: request.body) else {
            return .error(400, "Bad request.")
        }
        #if CHATTERBOX_RELAY && CHATTERBOX_HEADLESS
        guard request.fromGateway, DevRelay.shared.redeem(body.code) else {
            return .error(403, "This invitation expired or was already used. Create a new one on your Mac.")
        }
        var replacing: UUID?
        if let proof = request.headers[PairingUpgrade.header.lowercased()] {
            guard let previous = devices.first(where: {
                $0.encrypted != true && PairingUpgrade.matches(proof, hash: $0.tokenHash, secret: body.code)
            }) else {
                return .error(403, "Scan a fresh code from the Mac this phone is already paired with.")
            }
            replacing = previous.id
        }
        #else
        guard body.code.trimmingCharacters(in: .whitespaces) == pairingCode else {
            failedPairings += 1
            if failedPairings >= 5 { newPairingCode() }
            return .error(403, "That code doesn't match. Check Chatterbox → Settings → iPhone.")
        }
        #endif
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            return .error(503, "Couldn’t create a pairing. Generate a new code.")
        }
        let token = bytes.map { String(format: "%02x", $0) }.joined()
        let name = body.deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        var device = Device(name: name.isEmpty ? "iPhone" : String(name.prefix(60)), tokenHash: Self.hash(token))
        #if CHATTERBOX_RELAY && CHATTERBOX_HEADLESS
        device.encrypted = true
        device.replacing = replacing
        #endif
        devices.append(device)
        saveDevices()
        newPairingCode()
        return .json(Companion.PairResponse(token: token, macName: Host.current().localizedName ?? "Mac", addresses: Self.addresses))
    }

    /// A token for a connector (Claude, through ConnectorServer): paired like a phone, listed
    /// with the phones in Settings, and removed the same way.
    func issueToken(name: String) -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let token = bytes.map { String(format: "%02x", $0) }.joined()
        devices.append(Device(name: String(name.prefix(60)), tokenHash: Self.hash(token)))
        saveDevices()
        return token
    }

    func device(forToken token: String) -> Device? {
        guard !token.isEmpty else { return nil }
        let hash = Self.hash(token)
        return devices.first { $0.tokenHash == hash && $0.encrypted != true }
    }

    private func authorize(_ request: HTTPRequest) -> Device? {
        guard let token = request.headers[Companion.tokenHeader.lowercased()], !token.isEmpty else { return nil }
        let hash = Self.hash(token)
        guard let index = devices.firstIndex(where: {
            $0.tokenHash == hash && ($0.encrypted == true) == request.fromGateway
        }) else { return nil }
        var device = devices[index]
        if let old = device.replacing {
            // Retire the old token only once the new key has authenticated.
            guard request.method == "GET", request.path == "/v1/addresses",
                  let original = devices.first(where: { $0.id == old && $0.encrypted != true }) else { return nil }
            device.push = original.push
            device.replacing = nil
            devices[index] = device
            devices.removeAll { $0.id == old || $0.replacing == old }
            saveDevices()
        }
        return device
    }

    func clearPush(_ device: UUID, token: String? = nil) {
        guard let index = devices.firstIndex(where: { $0.id == device }),
              token == nil || devices[index].push?.token == token else { return }
        devices[index].push = nil
        saveDevices()
    }

    private func saveDevices() {
        defer {
            #if CHATTERBOX_HEADLESS
            try? RuntimePreferences.persistCurrent()
            #endif
        }
        if let data = try? JSONEncoder().encode(devices) { AppPreferences.defaults.set(data, forKey: Self.devicesKey) }
    }

    // MARK: - Helpers

    private static func newCode() -> String { String(format: "%06d", Int.random(in: 0...999_999)) }

    private static func hash(_ token: String) -> String {
        SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Only this Mac, the home network, and Tailscale may connect.
    private static func isAllowed(_ endpoint: NWEndpoint) -> Bool {
        guard case .hostPort(let host, _) = endpoint else { return false }
        switch host {
        case .ipv4(let address):
            let b = [UInt8](address.rawValue)
            return allowed(ipv4Bytes: b)
        case .ipv6(let address):
            let b = [UInt8](address.rawValue)
            guard b.count == 16 else { return false }
            if b[0..<10].allSatisfy({ $0 == 0 }), b[10] == 0xff, b[11] == 0xff { return allowed(ipv4Bytes: Array(b[12..<16])) }
            if b.dropLast().allSatisfy({ $0 == 0 }), b[15] == 1 { return true }       // ::1
            if b[0] == 0xfe, b[1] & 0xc0 == 0x80 { return true }                       // fe80::/10 link-local
            if b[0] & 0xfe == 0xfc { return true }                                     // fc00::/7, includes Tailscale's fd7a:115c:a1e0::/48
            return false
        default:
            return false
        }
    }

    private static func allowed(ipv4 ip: String) -> Bool {
        allowed(ipv4Bytes: ip.split(separator: ".").compactMap { UInt8($0) })
    }

    private static func allowed(ipv4Bytes b: [UInt8]) -> Bool {
        guard b.count == 4 else { return false }
        return b[0] == 127 || b[0] == 10 || (b[0] == 172 && (16...31).contains(b[1])) || (b[0] == 192 && b[1] == 168)
            || (b[0] == 169 && b[1] == 254) || (b[0] == 100 && (64...127).contains(b[1]))
    }
}

/// Turns chats into what the phone shows.
@MainActor
enum CompanionMapper {
    private static var lastCodexModelsTry = Date.distantPast

    /// Archived sessions, newest archived first; `query`'s words all in the title, project or
    /// latest line. Sidequests and automation runs (archived as they report back) stay out.
    static func archived(_ model: AppModel, query: String) -> [Companion.ChatSummary] {
        let words = query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        let archived = model.sessions
            .filter { $0.record.archivedAt != nil && !$0.isSidequest && $0.record.automationID == nil }
            .sorted { ($0.record.archivedAt ?? .distantPast) > ($1.record.archivedAt ?? .distantPast) }
        var found: [Companion.ChatSummary] = []
        for session in archived {
            if !words.isEmpty {
                let quickText = [session.title, projectName(session) ?? "", session.lastActionSummary ?? ""].joined(separator: " ").lowercased()
                guard words.allSatisfy(quickText.contains) else { continue }
            }
            let summary = summary(session, revision: model.companionRevision(of: session.id), worktreeOf: model.worktreeParent(of: session)?.id)
            if !words.isEmpty {
                let text = [summary.title, summary.project ?? "", summary.subtitle ?? ""].joined(separator: " ").lowercased()
                guard words.allSatisfy(text.contains) else { continue }
            }
            found.append(summary)
            if found.count >= 150 { break }
        }
        return found
    }

    // Read the Mac app's appearance preferences. The headless service has its own defaults
    // domain, and Dev and isolated test harnesses must never read the real app's.
    fileprivate static let iconDefaults: UserDefaults = {
        #if CHATTERBOX_HEADLESS
        if ProcessInfo.processInfo.environment["CHATTERBOX_PREFERENCES_SUITE"] == nil,
           let app = UserDefaults(suiteName: Flavor.current.appBundleID) { return app }
        #endif
        return AppPreferences.defaults
    }()

    static var viewIcons: [String: String] {
        guard let saved = iconDefaults.dictionary(forKey: MacToolbarView.preferenceKey) else { return [:] }
        var result: [String: String] = [:]
        for view in MacToolbarView.allCases {
            if let symbol = saved[view.id] as? String, !symbol.isEmpty { result[view.id] = symbol }
        }
        return result
    }

    static func chatList(_ model: AppModel, viewIcons: [String: String]? = nil) -> Companion.ChatList {
        var groups: [Companion.ChatGroup] = []
        let pinned = AppPreferences.defaults.stringArray(forKey: "macPinnedThreads") ?? []
        let activeHubs = (Hubs.lookup?() ?? Hubs.load()).filter { $0.archivedAt == nil }
        func summary(_ session: ChatSession) -> Companion.ChatSummary {
            Self.summary(session, revision: model.companionRevision(of: session.id), pinned: pinned,
                         worktreeOf: model.worktreeParent(of: session)?.id,
                         hubs: activeHubs)
        }
        if summaries.count > model.sessions.count * 2 {
            let ids = Set(model.sessions.map(\.id))
            summaries = summaries.filter { ids.contains($0.key) }
        }
        let projects = model.sidebarProjects
        if !projects.isEmpty {
            // Each project followed by its worktrees, as nested under it in the sidebar.
            let chats = projects.flatMap { [$0] + model.sidechats(of: $0) + model.worktrees(of: $0).flatMap { [$0] + model.sidechats(of: $0) } }
            groups.append(.init(id: "projects", kind: .projects, title: "Projects", chats: chats.map(summary)))
        }
        for studio in model.activeStudios {
            let chats = model.chats(in: studio).flatMap { model.studioFamily(of: $0) }
            groups.append(.init(id: "studio-" + studio.id.uuidString, kind: .studio, title: studio.name, chats: chats.map(summary),
                                studioID: studio.id, instructions: studio.instructions,
                                pins: nil))
        }
        for hub in model.activeHubs where hub.kind == .vertical {
            let chats = model.chats(in: hub).flatMap { model.studioFamily(of: $0) }
            groups.append(.init(id: "hub-" + hub.id.uuidString, kind: .studio, title: hub.name, chats: chats.map(summary),
                                hubID: hub.id, pins: nil))
        }
        let chats = model.sidebarChats.filter { $0.hasMessages || $0.record.sidechatOf != nil || !model.sidechats(of: $0).isEmpty }
            .flatMap { [$0] + model.sidechats(of: $0) }
        if !chats.isEmpty { groups.append(.init(id: "chats", kind: .chats, title: "Chats", chats: chats.map(summary))) }
        let agents = model.sidebarAgents.flatMap { [$0] + model.sidechats(of: $0) }
        if !agents.isEmpty { groups.append(.init(id: "agents", kind: .agents, title: "Agents", chats: agents.map(summary))) }
        var activity: [Companion.TurnCompletion] = []
        for session in model.sessions {
            activity.append(contentsOf: session.record.turnCompletions ?? [])
        }
        activity.sort { a, b in
            if a.endedAt == b.endedAt { return a.id.uuidString < b.id.uuidString }
            return a.endedAt > b.endedAt
        }
        let seen = model.seenByChat
        let listed = Set(groups.flatMap { $0.chats.map(\.id) })
        let extras = model.activeSessions.filter { !listed.contains($0.id) }.map(summary)
        return Companion.ChatList(revision: model.companionListRevision, groups: groups,
                                  directoryExtras: extras.isEmpty ? nil : extras, pins: nil, activity: Array(activity.prefix(500)), pressure: PressureHooks.snapshot(),
                                  seenAt: seen.isEmpty ? nil : seen, viewIcons: viewIcons ?? Self.viewIcons)
    }

    // MARK: Automations

    /// Every project's routines: the soonest to run first, then those switched off, by name.
    static func automations(_ model: AppModel) -> [Companion.AutomationRoutine] {
        let state = ProjectAutomations.loadState()
        return ProjectAutomations.routines(in: ProjectAutomations.load()).map { routine($0, state: state, model: model) }.sorted { a, b in
            switch (a.nextRunAt, b.nextRunAt) {
            case let (x?, y?) where x != y: x < y
            case (_?, nil): true
            case (nil, _?): false
            default: (a.title + "\u{0}" + a.project).localizedStandardCompare(b.title + "\u{0}" + b.project) == .orderedAscending
            }
        }
    }

    /// A routine's days (ProjectAutomations.routines) as the phone shows it: when it runs, who
    /// runs it, and its last run.
    static func routine(_ days: [ProjectAutomation], state: [String: AutomationRunState], model: AppModel, now: Date = Date()) -> Companion.AutomationRoutine {
        let first = days[0]
        let agent = agent(of: first, model: model)
        let modelName = first.model.map { id in
            agent == Backend.codex.rawValue ? CodexAppServer.shared.models.first { $0.model == id }?.displayName ?? id
                : ClaudeModels.shared.models.first { $0.value == id }?.displayName ?? id
        }
        let last = days.compactMap { day in state[day.id.uuidString].flatMap { run in run.lastRun.map { (at: $0, thread: run.threadID) } } }
            .max { $0.at < $1.at }
        let run = last?.thread.flatMap { id in model.sessions.first { $0.id == id } }
        let on = days.filter(\.enabled)
        let paused = Array(Set(days.filter { !$0.enabled }.map(\.weekday))).sorted()
        let agentName = first.agentID.flatMap { AgentStore.shared.agent(id: $0)?.name }
        let projectLabel: String
        if let agentName {
            projectLabel = agentName
        } else {
            projectLabel = first.projectFolder.map { projectSession($0, model: model)?.projectName ?? URL(fileURLWithPath: $0).lastPathComponent } ?? "General"
        }
        return .init(id: first.id, ids: days.map(\.id), title: first.title, instructions: first.instructions,
                     project: projectLabel,
                     projectFolder: first.projectFolder ?? "", reportSessionID: first.reportSessionID,
                     reportSessionTitle: (first.isGeneral || first.isAgent) ? first.reportingTitle : nil,
                     agentID: first.agentID, agentName: agentName,
                     agent: agent, model: modelName, effort: first.effort.map(RuntimePaths.effortLabel),
                     days: Array(Set(days.map(\.weekday))).sorted(), hour: first.hour, minute: first.minute,
                     enabled: !on.isEmpty, pausedDays: on.isEmpty || paused.isEmpty ? nil : paused,
                     lastRunAt: last?.at, lastThreadID: run?.id, lastResult: run?.lastActionSummary, isRunning: run?.isRunning,
                     nextRunAt: on.compactMap { ProjectAutomations.nextOccurrence(of: $0, after: now) }.min())
    }

    /// Who does an automation's runs: its own agent, its preset's, or else its project's.
    static func agent(of automation: ProjectAutomation, model: AppModel) -> String {
        if let folder = automation.projectFolder, let project = projectSession(folder, model: model) {
            return ChatSession.automationBackend(automation, project: project).rawValue
        }
        if automation.isGeneral || automation.isAgent {
            if let id = automation.reportSessionID, let report = model.sessions.first(where: { $0.id == id }) {
                return ChatSession.automationBackend(automation, project: report).rawValue
            }
            return (automation.backend.flatMap(Backend.init(rawValue:))
                ?? (automation.model == nil ? automation.preset.flatMap { id in ModelPresets.shared.presets.first { $0.id == id }?.backend } : nil)
                ?? Backend(rawValue: AppPreferences.defaults.string(forKey: "defaultBackend") ?? "") ?? .claude).rawValue
        }
        return automation.backend.flatMap(Backend.init(rawValue:))?.rawValue ?? Backend.claude.rawValue
    }

    /// A project's own session, where its automations report.
    private static func projectSession(_ folder: String, model: AppModel) -> ChatSession? {
        model.activeSessions.first { $0.record.projectFolder == folder && $0.record.worktreeOf == nil && $0.record.sidechatOf == nil }
    }

    static func pin(_ pin: Pin) -> Companion.Pin {
        .init(id: pin.id, title: pin.title, kind: pin.kind.rawValue,
              target: pin.kind == .website ? (PinStore.normalizedURL(pin.target)?.absoluteString ?? pin.target) : pin.target)
    }

    /// A worktree's session: its branch, which the session list names it by.
    static func worktreeBranch(_ session: ChatSession) -> String? {
        session.record.worktreeOf != nil ? (session.record.worktreeBranch ?? session.projectName) : nil
    }

    /// A project's own session: the project's name (its nickname, or its folder's).
    static func projectName(_ session: ChatSession) -> String? {
        session.record.projectFolder != nil ? session.projectName : nil
    }

    /// A session's name as the phone's session list shows it: its worktree's branch, its
    /// project's name, or its own title. Under a project's (or branch's) name, the session's
    /// own title, when that says more. The Desk names its cards this way.
    static func heading(_ session: ChatSession) -> (title: String, subtitle: String?) {
        let project = projectName(session)
        let title = worktreeBranch(session) ?? project ?? session.title
        guard let project else { return (title, nil) }
        let own = session.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let repeats = own.isEmpty || own == "New chat" || [title, project].contains { own.caseInsensitiveCompare($0) == .orderedSame }
        return (title, repeats ? nil : own)
    }

    /// Each session's summary as of its revision (see AppModel.companionRevision), kept up to a
    /// minute: turn counts and the thumbnail's file can change without one. The phone asks for
    /// every session's on each refresh, and working them all out again held the main thread.
    private static var summaries: [UUID: (revision: Int, running: Bool, made: Date, summary: Companion.ChatSummary)] = [:]

    /// `revision` caches it; without one it's worked out afresh.
    static func summary(_ session: ChatSession, revision: Int? = nil, pinned: [String]? = nil, worktreeOf: UUID? = nil,
                        hubs: [Hub]? = nil) -> Companion.ChatSummary {
        let running = session.isRunning || session.hasBackgroundWork
        var summary: Companion.ChatSummary
        if let revision, let cached = summaries[session.id], cached.revision == revision, cached.running == running,
           Date().timeIntervalSince(cached.made) < 60 {
            summary = cached.summary
        } else {
            summary = makeSummary(session)
            if let revision { summaries[session.id] = (revision, running, Date(), summary) }
        }
        summary.pinnedRank = (pinned ?? AppPreferences.defaults.stringArray(forKey: "macPinnedThreads") ?? []).firstIndex(of: session.id.uuidString)
        summary.projectIcon = CompanionProjectIconCache.shared.iconInfo(for: session.record.projectFolder)?.key
        let queued = session.queuedItems.count
        summary.queuedCount = queued > 0 ? queued : nil
        summary.agentID = session.record.agentID
        if CompanionServer.shared.model?.isAgentWork(session) == true {
            summary.sidechatOf = nil
        }
        summary.worktreeOf = worktreeOf
        summary.hubID = session.record.hubID
        summary.continuedIn = session.record.continuedIn
        summary.freshStart = session.record.freshStart.map { .init(failed: $0.failed) }
        let threadFolder = session.record.threadFolder
        summary.threadFolder = threadFolder
        summary.hubName = nil
        summary.spaceName = nil
        let activeHubs = hubs ?? (Hubs.lookup?() ?? Hubs.load()).filter { $0.archivedAt == nil }
        let space = SpaceMain.space(of: session.record, hubs: activeHubs)
        summary.canBeMain = space == nil ? nil : true
        summary.mainSince = space == nil ? nil : session.record.mainSince
        let matchedHub: Hub? = if let hid = session.record.hubID {
            activeHubs.first(where: { $0.id == hid })
        } else if let pf = session.record.projectFolder {
            {
                let normPF = RuntimePaths.normalize(pf)
                return activeHubs.first(where: { hub in
                    hub.spokes.contains { $0.kind == .project && (normPF == $0.normalizedTarget || normPF.hasPrefix($0.normalizedTarget + "/")) }
                })
            }()
        } else {
            nil
        }
        if let hub = matchedHub {
            summary.hubName = hub.name
            let customNames = Self.loadSpaceStrings("SpaceNames.json")
            func resolveSpace(for path: String, fallbackToSubfolder: Bool) -> String? {
                let norm = RuntimePaths.normalize(path)
                if let spoke = projectSpaces(in: hub, containing: norm).max(by: {
                    $0.normalizedTarget.count < $1.normalizedTarget.count
                }) {
                    let key = "project:\(spoke.normalizedTarget)"
                    return customNames[key]
                        ?? Self.nonEmpty(spoke.label)
                        ?? URL(fileURLWithPath: spoke.normalizedTarget).lastPathComponent
                }
                if fallbackToSubfolder, norm != RuntimePaths.normalize(hub.folder) {
                    return URL(fileURLWithPath: norm).lastPathComponent
                }
                return nil
            }
            if let tf = threadFolder {
                summary.spaceName = resolveSpace(for: tf, fallbackToSubfolder: true)
            } else if let pf = session.record.projectFolder {
                summary.spaceName = resolveSpace(for: pf, fallbackToSubfolder: false)
            }
        }
        let subagents = session.backgroundTasks
            .filter { $0.kind == .agent }
            .map { Companion.BackgroundTask(id: $0.id, kind: $0.kind.rawValue, title: $0.title, detail: $0.detail, startedAt: $0.startedAt) }
        summary.activeSubagents = subagents.isEmpty ? nil : subagents
        return summary
    }

    // MARK: - Hubs (Phase 3)

    private static func nonEmpty(_ text: String?) -> String? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }

    private static var cachedSpaceStrings: [String: (mtime: Date, values: [String: String])] = [:]

    private static func loadSpaceStrings(_ filename: String) -> [String: String] {
        let url = RuntimePaths.data.appendingPathComponent(filename)
        let mtime = (try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date) ?? .distantPast
        if let hit = cachedSpaceStrings[filename], hit.mtime == mtime { return hit.values }
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([String: String].self, from: data) else {
            cachedSpaceStrings[filename] = (mtime, [:])
            return [:]
        }
        cachedSpaceStrings[filename] = (mtime, decoded)
        return decoded
    }

    /// The work command can also target named folders inside a Hub. Include
    /// those in the mobile directory, without linking arbitrary subfolders.
    static func projectSpaces(in hub: Hub, containing thread: String? = nil) -> [HubSpoke] {
        func containsThread(_ folder: String) -> Bool {
            guard let thread else { return true }
            return thread == folder || thread.hasPrefix(folder + "/")
        }
        var result = hub.spokes.filter { $0.kind == .project && containsThread($0.normalizedTarget) }
        guard hub.kind == .vertical else { return result }
        let prefix = "project:" + RuntimePaths.normalize(hub.folder) + "/"
        let names = loadSpaceStrings("SpaceNames.json")
        var seen = Set(result.map(\.normalizedTarget))
        for key in names.keys.sorted() where key.hasPrefix(prefix) {
            let folder = String(key.dropFirst("project:".count))
            guard containsThread(folder), seen.insert(folder).inserted, let label = nonEmpty(names[key]) else { continue }
            let url = URL(fileURLWithPath: folder)
            var directory: ObjCBool = false
            guard url.standardizedFileURL.path == folder, url.resolvingSymlinksInPath().path == folder,
                  FileManager.default.fileExists(atPath: folder, isDirectory: &directory), directory.boolValue else { continue }
            result.append(HubSpoke(kind: .project, target: folder, label: label))
        }
        return result
    }

    static func hubList(_ model: AppModel) -> Companion.HubList {
        let registry = ContextTags.load()
        let spaceSymbols = loadSpaceStrings("SpaceIcons.json")
        let spaceNames = loadSpaceStrings("SpaceNames.json")
        let agents = AgentStore.shared.snapshot().agents
        let byID = Dictionary(
            model.activeSessions.filter { $0.record.agentID == nil }.map { ($0.id, $0) },
            uniquingKeysWith: { a, _ in a }
        )
        let verticalHubs = model.activeHubs.filter { $0.kind == .vertical }

        func spaceThreads(forNormalizedFolder norm: String) -> [ChatSession] {
            var seen = Set<UUID>()
            var matched: [ChatSession] = []
            for s in model.nonStudioSessions(underNormalizedFolder: norm) where seen.insert(s.id).inserted {
                if let pf = s.record.projectFolder, RuntimePaths.normalize(pf) == norm {
                    matched.append(s)
                    continue
                }
                if let tf = s.record.threadFolder {
                    let normTF = RuntimePaths.normalize(tf)
                    if normTF == norm || normTF.hasPrefix(norm + "/") {
                        matched.append(s)
                    }
                }
            }
            return matched.sorted { $0.record.updatedAt > $1.record.updatedAt }
        }

        func makeSpaceSummary(folder: String, fallbackName: String, role: String?, id: String) -> Companion.HubSpaceSummary {
            let norm = RuntimePaths.normalize(folder)
            let key = "project:\(norm)"
            let name = spaceNames[key] ?? fallbackName
            let symbol = spaceSymbols[key]
            let iconRev = CompanionProjectIconCache.shared.iconInfo(for: norm)?.key
            let slugs = registry.slugs(forProject: norm)
            let playbooks = slugs.compactMap { registry.tag(for: $0)?.name }
            let threads = spaceThreads(forNormalizedFolder: norm)
            // One opened for an empty Space, not written in yet, is the one to go back to.
            let main = SpaceMain.main(of: norm, in: threads, hubs: verticalHubs)
                ?? threads.first { $0.record.mainPending == true && SpaceMain.space(of: $0.record, hubs: verticalHubs)?.folder == norm }
            return Companion.HubSpaceSummary(
                id: id,
                name: name,
                role: role,
                folder: norm,
                iconSymbol: symbol,
                iconRevision: iconRev,
                playbooks: playbooks.isEmpty ? nil : playbooks,
                threadIDs: threads.map(\.id),
                mainID: main?.id,
                mainSince: main?.record.mainSince,
                suggestedMainID: main == nil ? threads.first { SpaceMain.space(of: $0.record, hubs: verticalHubs)?.folder == norm }?.id : nil,
                hasMainThreads: true
            )
        }

        let hubSummaries: [Companion.HubSummary] = model.activeHubs.map { hub in
            var spaces: [Companion.HubSpaceSummary] = []
            var seenFolders: Set<String> = []

            if hub.kind == .vertical {
                for spoke in projectSpaces(in: hub) {
                    let norm = spoke.normalizedTarget
                    guard seenFolders.insert(norm).inserted else { continue }
                    let fallback = Self.nonEmpty(spoke.label)
                        ?? URL(fileURLWithPath: norm).lastPathComponent
                    spaces.append(makeSpaceSummary(folder: norm, fallbackName: fallback, role: spoke.role, id: spoke.id))
                }
            } else if let slug = hub.tagSlug, !slug.isEmpty {
                // By Playbook view: gather all Spaces across vertical Hubs + standalone Projects carrying this Playbook.
                for vHub in verticalHubs {
                    for spoke in vHub.spokes where spoke.kind == .project {
                        let norm = spoke.normalizedTarget
                        guard registry.slugs(forProject: norm).contains(slug), seenFolders.insert(norm).inserted else { continue }
                        let fallback = Self.nonEmpty(spoke.label)
                            ?? URL(fileURLWithPath: norm).lastPathComponent
                        spaces.append(makeSpaceSummary(folder: norm, fallbackName: fallback, role: vHub.name, id: "pb:\(norm)"))
                    }
                }
                for folder in registry.projectTags.keys.sorted() {
                    let norm = RuntimePaths.normalize(folder)
                    guard registry.slugs(forProject: norm).contains(slug), seenFolders.insert(norm).inserted else { continue }
                    let fallback = URL(fileURLWithPath: norm).lastPathComponent
                    spaces.append(makeSpaceSummary(folder: norm, fallbackName: fallback, role: nil, id: "pb:\(norm)"))
                }
                spaces.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            }

            // Collect all threads for this Hub: direct hubID threads + all Space threads (deduplicated).
            var seenThreadIDs: Set<UUID> = []
            var combinedThreads: [ChatSession] = []
            for s in model.indexedHubSessions(in: hub) where seenThreadIDs.insert(s.id).inserted {
                combinedThreads.append(s)
            }
            for sp in spaces {
                for tid in sp.threadIDs where seenThreadIDs.insert(tid).inserted {
                    if let s = byID[tid] { combinedThreads.append(s) }
                }
            }
            combinedThreads.sort { a, b in
                if a.isWaitingOnYou != b.isWaitingOnYou { return a.isWaitingOnYou }
                if a.isRunning != b.isRunning { return a.isRunning }
                return a.record.updatedAt > b.record.updatedAt
            }

            let hubAgents = agents.filter { agent in
                agent.effectiveScopes.contains { $0.kind == "hub" && $0.scopeID?.caseInsensitiveCompare(hub.id.uuidString) == .orderedSame }
            }.map(\.id)

            return Companion.HubSummary(
                id: hub.id,
                name: hub.name,
                kind: hub.kind.rawValue,
                folder: hub.folder,
                tagSlug: hub.tagSlug,
                summary: hub.summary,
                spaces: spaces,
                agentIDs: hubAgents.isEmpty ? nil : hubAgents,
                threadIDs: combinedThreads.map(\.id)
            )
        }
        return Companion.HubList(hubs: hubSummaries)
    }

    static func hubContextDocument(for hub: Hub, spaceFolder: String?) -> Companion.HubContextDocument {
        hub.ensureFolderStructure()
        let fm = FileManager.default
        if let rawSpace = spaceFolder, !rawSpace.isEmpty {
            let norm = RuntimePaths.normalize(rawSpace)
            if hub.kind == .vertical, let spoke = projectSpaces(in: hub, containing: norm).first(where: { $0.normalizedTarget == norm }) {
                let customNames = loadSpaceStrings("SpaceNames.json")
                let displayName = customNames["project:\(norm)"]
                    ?? Self.nonEmpty(spoke.label)
                    ?? URL(fileURLWithPath: norm).lastPathComponent
                let result = hub.ensureSpaceContextFile(for: spoke, displayName: displayName)
                let content = (try? String(contentsOfFile: result.path, encoding: .utf8)) ?? ""
                return Companion.HubContextDocument(
                    title: "\(displayName) · \(URL(fileURLWithPath: result.path).lastPathComponent)",
                    subtitle: "\(hub.name) Space guide",
                    path: result.path,
                    content: content
                )
            }
            for candidate in ["CONTEXT.md", "AGENTS.md", "CLAUDE.md"] {
                let path = (norm as NSString).appendingPathComponent(candidate)
                if fm.fileExists(atPath: path) {
                    let content = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
                    return Companion.HubContextDocument(
                        title: "\(URL(fileURLWithPath: norm).lastPathComponent) · \(candidate)",
                        subtitle: "Space guide",
                        path: path,
                        content: content
                    )
                }
            }
        }
        let content = (try? String(contentsOfFile: hub.contextFile, encoding: .utf8)) ?? ""
        return Companion.HubContextDocument(
            title: "\(hub.name) · CONTEXT.md",
            subtitle: hub.kind == .tagBacked ? "Playbook guide" : "Hub guide",
            path: hub.contextFile,
            content: content
        )
    }

    private static func makeSummary(_ session: ChatSession) -> Companion.ChatSummary {
        let activity = activity(session)
        return .init(id: session.id, title: session.title,
                     project: projectName(session),
                     subtitle: session.lastActionSummary,
                     backend: session.record.backend.rawValue,
                     isRunning: session.isRunning || session.hasBackgroundWork,
                     isWaitingOnYou: session.isWaitingOnYou,
                     updatedAt: session.record.updatedAt,
                     pins: nil,
                     worktreeBranch: worktreeBranch(session),
                     sidechatOf: session.record.sidechatOf,
                     sidequestOf: session.record.sidequestOf, sidequestTask: session.record.sidequestTask,
                     sidequestReturned: session.record.sidequestOf != nil ? session.record.sidequestReturned != nil : nil,
                     tags: session.tags.isEmpty ? nil : session.tags,
                     turnsToday: activity.day, turnsThisWeek: activity.week, turnsPerDay: activity.perDay,
                     thumbnail: thumbnail(session),
                     projectIcon: CompanionProjectIconCache.shared.iconInfo(for: session.record.projectFolder)?.key,
                     turnStartedAt: session.isRunning ? session.record.turnStartedAt : nil,
                     canPromote: ChatPromotion.eligible(session), brief: session.record.brief,
                     workOf: session.record.workOf, bedrockModel: session.record.bedrockModel,
                     queuedCount: session.queuedItems.isEmpty ? nil : session.queuedItems.count,
                     agentID: session.record.agentID,
                     latestMedia: latestMediaSummary(session))
    }

    /// Lightweight metadata for the newest final reply's display images/GIFs on recently active
    /// chats (updated within 2 hours), so the phone prefetches them before you tap into the chat.
    private static func latestMediaSummary(_ session: ChatSession) -> [Companion.File]? {
        guard session.historyLoaded, Date().timeIntervalSince(session.record.updatedAt) < 7200 else { return nil }
        guard let last = session.items.last(where: { $0.kind == .assistant && $0.phase == .final }) else { return nil }
        let folder = session.workingFolder
        let made = ChatSession.madeFiles(last, folder: folder)
        let stills = Array((ChatSession.referencedImages(in: last.text, folder: folder) + made.images).prefix(8))
        let gifs = (ChatSession.referencedMedia(in: last.text, folder: folder) + made.media)
            .filter { $0.pathExtension.lowercased() == "gif" }.prefix(4)
        var files: [Companion.File] = stills.map { url in
            let dims = imageDimensions(url)
            return .init(id: ChatSession.mediaID(url.path), name: url.lastPathComponent,
                         mediaType: "image/" + url.pathExtension.lowercased(), isImage: true,
                         revision: fileRevision(url), width: dims?.0, height: dims?.1)
        }
        files += gifs.map { url in
            .init(id: ChatSession.mediaID(url.path), name: url.lastPathComponent,
                  mediaType: "application/octet-stream", isImage: false, revision: fileRevision(url))
        }
        return files.isEmpty ? nil : files
    }

    /// Targets to pre-warm in ThumbnailCache when a turn ends.
    static func latestReplyImageTargets(for session: ChatSession) -> [(url: URL, maxPixels: Int)] {
        guard let last = session.items.last(where: { $0.kind == .assistant && $0.phase == .final }) else { return [] }
        let folder = session.workingFolder
        let made = ChatSession.madeFiles(last, folder: folder)
        let stills = Array((ChatSession.referencedImages(in: last.text, folder: folder) + made.images).prefix(8))
        let maxPixels = stills.count > 1 ? MobileSharedMedia.gridDisplayPixels : MobileSharedMedia.singleDisplayPixels
        return stills.map { ($0, maxPixels) }
    }

    /// Up to 4 newest images/GIFs from the final reply for rich push pre-caching on the phone.
    static func latestReplyPushMedia(for session: ChatSession) -> [MobilePush.PushMedia] {
        guard let last = session.items.last(where: { $0.kind == .assistant && $0.phase == .final }) else { return [] }
        let folder = session.workingFolder
        let made = ChatSession.madeFiles(last, folder: folder)
        let stills = Array((ChatSession.referencedImages(in: last.text, folder: folder) + made.images).prefix(8))
        let maxPixels = stills.count > 1 ? MobileSharedMedia.gridDisplayPixels : MobileSharedMedia.singleDisplayPixels
        var items: [MobilePush.PushMedia] = stills.prefix(4).map { url in
            MobilePush.PushMedia(id: ChatSession.mediaID(url.path), name: url.lastPathComponent,
                                 revision: fileRevision(url), maxPixels: maxPixels, isImage: true)
        }
        if items.count < 4 {
            let gifs = (ChatSession.referencedMedia(in: last.text, folder: folder) + made.media)
                .filter { $0.pathExtension.lowercased() == "gif" }
            for url in gifs.prefix(4 - items.count) {
                items.append(MobilePush.PushMedia(id: ChatSession.mediaID(url.path), name: url.lastPathComponent,
                                                  revision: fileRevision(url), maxPixels: nil, isImage: false))
            }
        }
        return items
    }

    private static func thumbnail(_ session: ChatSession) -> Companion.File? {
        guard let url = session.latestThumbnailURL(),
              let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]) else { return nil }
        return .init(id: ChatSession.mediaID(url.path), name: url.lastPathComponent,
                     mediaType: "image/jpeg", isImage: true,
                     revision: "\(values.contentModificationDate?.timeIntervalSince1970 ?? 0)|\(values.fileSize ?? 0)")
    }

    /// Turns in the last day and week (from recorded turn times), and the lifetime average a day.
    private static func activity(_ session: ChatSession) -> (day: Int, week: Int, perDay: Double) {
        let now = Date()
        let dates = session.record.turnDates ?? []
        let day = dates.filter { now.timeIntervalSince($0) < 86_400 }.count
        let week = dates.filter { now.timeIntervalSince($0) < 7 * 86_400 }.count
        let turns: Int
        if let indexed = session.indexedUserTurnCount, !session.historyLoaded {
            turns = indexed
        } else {
            let items = session.items
            var count = 0
            for index in items.indices where items[index].kind == .user { count += 1 }
            turns = count
        }
        let days = max(1, now.timeIntervalSince(session.record.createdAt) / 86_400)
        return (day, week, (Double(turns) / days * 10).rounded() / 10)
    }

    static func detail(_ session: ChatSession, model: AppModel) -> Companion.ChatDetail {
        session.ensureHistory()
        // The newest rows, without copying a long transcript to count the rest.
        let items = session.items
        var shown: [DisplayItem] = [], total = 0
        for index in items.indices.reversed() where !(items[index].kind == .thought && items[index].text.isEmpty) {
            total += 1
            if shown.count < Companion.itemLimit { shown.append(items[index]) }
        }
        shown.reverse()
        // Preserve canonical order of queued messages even across long turns or after reordering.
        let allQueued = items.filter { $0.kind == .user && $0.queued == true }
        if !allQueued.isEmpty {
            shown.removeAll { $0.kind == .user && $0.queued == true }
            shown.append(contentsOf: allQueued)
        }
        let folder = session.workingFolder
        let revision = model.companionRevision(of: session.id)
        return .init(revision: revision, summary: summary(session, revision: revision, worktreeOf: model.worktreeParent(of: session)?.id),
                     settings: session.settingsDescription,
                     items: shown.map { item($0, folder: folder) }, earlierCount: total - shown.count,
                     options: options(session), isArchived: session.record.archivedAt != nil,
                     canFork: model.canFork(session),
                     turnStartedAt: session.isRunning ? session.record.turnStartedAt : nil,
                     backgroundTasks: session.backgroundTasks.map {
                         .init(id: $0.id, kind: $0.kind.rawValue, title: $0.title, detail: $0.detail, startedAt: $0.startedAt)
                     },
                     contextFraction: session.contextUsage[session.record.backend]?.fraction,
                     contextTokens: session.contextUsage[session.record.backend]?.used,
                     geminiMediaBytes: session.geminiMediaBudget?.bytes,
                     geminiMediaExceeded: session.geminiMediaBudget?.exceeded == true ? true : nil,
                     folder: session.workingFolder,
                     commands: commands(session).map { .init(name: $0.name, detail: $0.description, argumentHint: $0.argumentHint) },
                     nextSteps: NextSteps.shared.suggestions(for: session).nilIfEmpty,
                     work: session.record.agentID == nil && session.record.workOf == nil ? WorkThreadStore.shared.workThreads(of: session).nilIfEmpty : nil,
                     workOfTitle: model.isAgentWork(session) ? nil : session.record.workOf.flatMap { id in model.sessions.first { $0.id == id }?.title },
                     branch: branch(session), machine: session.runMachine?.name,
                     studio: session.record.studioID.flatMap { model.studio($0) }?.name,
                     tools: ThreadTools.shared.chips(for: session),
                     pressureWaiting: session.pressureWaitingText,
                     autoResumeQueued: session.autoResumeQueued ? true : nil,
                     autoResumePausedReason: session.autoResumePausedReason,
                     rateLimitRetry: session.rateLimitedRequest.map {
                         .init(requestID: $0.id, backend: session.record.backend == .claude ? "codex" : "claude")
                     })
    }

    /// When git was last asked about each folder for the phone: the service doesn't open chats,
    /// so nothing else keeps its git status current.
    private static var gitAsked: [String: Date] = [:]
    private static func branch(_ session: ChatSession) -> String? {
        guard let folder = session.record.projectFolder else { return nil }
        if Date().timeIntervalSince(gitAsked[folder] ?? .distantPast) > 60 {
            gitAsked[folder] = Date()
            Task { await GitStatusStore.shared.refresh(folder) }
        }
        return GitStatusStore.shared.status(for: folder)?.branch
    }

    /// The chat's slash commands, or its Codex skills, as the Mac's "/" menu lists them.
    static func commands(_ session: ChatSession) -> [SlashCommand] {
        session.availableSlashCommands
    }

    private static var lastClaudeModelsTry = Date.distantPast
    private static func claudeOptionID(_ model: String) -> String {
        let models = ClaudeModels.shared.models
        guard !models.isEmpty, !models.contains(where: { $0.value == model }) else { return model }
        let info = ClaudeModels.shared.info(model)
        return models.contains(where: { $0.value == info.value }) ? info.value : model
    }

    static func options(_ session: ChatSession) -> Companion.ChatOptions {
        let isCodex = session.record.backend == .codex
        // Refresh stale model lists in the background so the phone stays current without restarts.
        if Date().timeIntervalSince(lastCodexModelsTry) > 60 {
            lastCodexModelsTry = Date()
            Task { await CodexAppServer.shared.refreshModelsIfStale(force: false) }
        }
        if Date().timeIntervalSince(lastClaudeModelsTry) > 60 {
            lastClaudeModelsTry = Date()
            Task { await ClaudeModels.shared.refresh() }
            Task { await GeminiModels.shared.refresh() }
        }
        let selectedClaude = claudeOptionID(session.record.model)
        let claude = ClaudeModels.partition(ClaudeModels.shared.models, including: selectedClaude).current.map {
            // Full names ("Opus 5.5"), as the Mac's chip says them; the description without the name.
            Companion.ModelOption(id: $0.value, name: $0.fullName, detail: $0.summary, efforts: $0.efforts, defaultEffort: nil)
        }
        let codex = [Companion.ModelOption(id: "", name: "Codex default", detail: "Whatever Codex uses when none is picked", efforts: [], defaultEffort: nil)]
            + CodexModelCatalog.entries(CodexAppServer.shared.models, chosen: session.record.codex?.model)
                .filter { $0.isCurrent || $0.model.model == session.record.codex?.model }.map { entry in
                Companion.ModelOption(id: entry.model.model, name: entry.name,
                                      detail: entry.model.isDefault ? "Codex's default" : "",
                                      efforts: entry.model.efforts, defaultEffort: entry.model.defaultEffort)
            }
        // The PC's list, as the Mac's picker loads it (at most once a minute).
        Task { await PCModels.shared.refresh() }
        let open = PCModels.shared.models.map {
            Companion.ModelOption(id: $0, name: $0, detail: $0 == PCModels.recommended ? "On \(RemoteMachine.pc.name); fits its graphics card, fastest" : "On \(RemoteMachine.pc.name)",
                                  efforts: [], defaultEffort: nil)
        }
        let gemini = GeminiModels.shared.models.map {
            Companion.ModelOption(id: $0.id, name: $0.name, detail: $0.id == GeminiModels.shared.defaultModel ? "Gemini's default" : "",
                                  efforts: GeminiModels.shared.efforts, defaultEffort: GeminiModels.shared.defaultEffort)
        }
        let bedrock = BedrockModels.shared.models.map {
            Companion.ModelOption(
                id: $0.id,
                name: $0.name,
                detail: $0.isClaude ? "\($0.provider) · native Bedrock"
                    : $0.supportsImages ? "\($0.provider) · Bedrock Converse" : "\($0.provider) · Bedrock Converse · text-only",
                efforts: $0.isClaude ? ["low", "medium", "high"] : [],
                defaultEffort: $0.isClaude ? "medium" : nil
            )
        }
        let modes: [Companion.ModeOption] = if session.record.isReadOnlySidechat {
            [Companion.ModeOption(
                id: PermissionModes.sidechatModeID,
                title: PermissionModes.sidechatTitle,
                detail: PermissionModes.sidechatDetail,
                systemImage: PermissionModes.sidechatSystemImage,
                isUnrestricted: false
            )]
        } else {
            PermissionModes.modes(for: session.record.backend).map {
                Companion.ModeOption(id: $0.id, title: $0.title, detail: $0.detail, systemImage: $0.systemImage, isUnrestricted: $0.isUnrestricted)
            }
        }
        let presets: [Companion.PresetOption] = []
        return .init(backend: session.record.backend.rawValue,
                     // The phone matches by id: name the chat's model as the list does
                     // ("claude-opus-5-5" and "opus" can be the same entry).
                     model: isCodex ? (session.record.codex?.model ?? "")
                        : session.record.backend == .gemini ? (session.record.gemini?.model ?? GeminiModels.shared.defaultModel)
                        : claudeOptionID(session.record.model),
                     effort: isCodex ? (session.record.codex?.effort ?? "")
                        : session.record.backend == .gemini ? (session.record.gemini?.effort ?? "") : session.record.effort,
                     claudeModels: claude, codexModels: codex, modes: modes, mode: session.mode.id, presets: presets,
                     fastMode: session.supportsFastMode && session.record.bedrockModel == nil ? session.fastMode : nil,
                     openModels: PCModels.enabled ? open : nil, openModel: session.record.openModel,
                     geminiModels: gemini,
                     bedrockModels: (BedrockModels.enabled || session.record.bedrockModel != nil) ? bedrock : nil,
                     bedrockModel: session.record.bedrockModel)
    }

    /// A chat that's never saved, set up as a new one would be, then with `picks` applied:
    /// the phone shows its options while you choose, before anything is created.
    /// The Mac's displays, left to right, measured from the top left of their union.
    static func displays() -> [Companion.MacDisplay] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return [] }
        // Mirrored displays show the same picture: keep one of each set.
        let frames = ids.prefix(Int(count)).filter { CGDisplayMirrorsDisplay($0) == kCGNullDirectDisplay }.map(CGDisplayBounds)
        let union = frames.reduce(CGRect.null) { $0.union($1) }
        return frames.sorted { ($0.minX, $0.minY) < ($1.minX, $1.minY) }.map {
            .init(x: $0.minX - union.minX, y: $0.minY - union.minY, width: $0.width, height: $0.height)
        }
    }

    static func draftChat(_ picks: Companion.SettingsRequest, studio: Studio?, project: ChatSession? = nil) -> ChatSession {
        if let project {
            // A project's new Sidechat starts on its project's agent and settings.
            let draft = ChatSession(record: ChatSession.sidechatRecord(of: project, anchor: project, number: 1))
            apply(picks, to: draft)
            return draft
        }
        let defaults = AppPreferences.defaults
        var record = ConversationRecord(model: defaults.string(forKey: "defaultModel") ?? "default",
                                        effort: defaults.string(forKey: "defaultEffort") ?? "", personality: .friendly)
        record.activeBackend = Backend(rawValue: defaults.string(forKey: "defaultBackend") ?? "") ?? .claude
        record.claudeMode = PermissionModes.defaultClaude
        record.studioID = studio?.id
        record.studioFolder = studio?.folder
        let draft = ChatSession(record: record)
        // What a new one of these last used, as a new session would start.
        ModelSelection.startLikeLast(draft, kind: studio == nil ? .chats : .studios)
        if let id = picks.preset, let preset = ModelPresets.shared.presets.first(where: { $0.id == id }) {
            ModelPresets.shared.apply(preset, to: draft)
        }
        var rest = picks
        rest.preset = nil
        apply(rest, to: draft)
        return draft
    }

    /// What `session` would run on with `picks` applied, on a copy: the session is untouched
    /// (the Desk's Continue, choosing its model before it's sent).
    static func draftChat(_ picks: Companion.SettingsRequest, like session: ChatSession) -> ChatSession {
        var record = session.record
        record.id = UUID()
        // Settings only: no transcript to hand over when the agent changes.
        record.items = []
        record.claudeSessionID = nil
        record.codex?.threadId = nil
        record.gemini?.sessionId = nil
        let draft = ChatSession(record: record)
        apply(picks, to: draft)
        return draft
    }

    /// Changes a chat's settings the way the Mac's controls do.
    static func apply(_ change: Companion.SettingsRequest, to session: ChatSession) {
        if let backend = change.backend.flatMap(Backend.init(rawValue:)), backend != session.record.backend {
            session.setBackend(backend)
            // The switch waits for a running reply: a model or effort meant for the new agent
            // mustn't land on the one still answering (2026-11-21: "Gemini · opus").
            guard session.record.backend == backend else { return }
        }
        if let open = change.openModel {
            session.setOpenModel(open.isEmpty ? nil : open)
        } else if change.model != nil, session.record.openModel != nil {
            session.setOpenModel(nil)
        }
        if let bedrock = change.bedrockModel {
            session.setBedrockModel(bedrock.isEmpty ? nil : bedrock)
        } else if change.model != nil, session.record.bedrockModel != nil {
            session.setBedrockModel(nil)
        }
        switch session.record.backend {
        case .codex:
            if let model = change.model { session.setCodexModel(model.isEmpty ? nil : model) }
            if let effort = change.effort { session.setCodexEffort(effort.isEmpty ? nil : effort) }
        case .claude:
            if let model = change.model, !model.isEmpty { session.setModel(model) }
            if let effort = change.effort { session.setEffort(effort) }
        case .gemini:
            if let model = change.model, !model.isEmpty { session.setGeminiModel(model) }
            if let effort = change.effort { session.setGeminiEffort(effort) }
        }
        if let mode = change.mode { session.setMode(mode) }
        if let fast = change.fastMode { session.setFastMode(fast) }
        if let id = change.preset, let preset = ModelPresets.shared.presets.first(where: { $0.id == id }) {
            ModelPresets.shared.apply(preset, to: session)
        }
    }

    /// A file's modification time and size, which change when it does.
    static func fileRevision(_ url: URL) -> String? {
        guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]) else { return nil }
        return "\(values.contentModificationDate?.timeIntervalSince1970 ?? 0)|\(values.fileSize ?? 0)"
    }

    private static var dimensionCache: [String: (Int, Int)] = [:]

    /// Orientation-adjusted pixel dimensions read from the image header only (no pixel decode).
    static func imageDimensions(_ url: URL) -> (Int, Int)? {
        guard MediaKind.isStillImage(url.path) else { return nil }
        let key = "\(url.path)|\(fileRevision(url) ?? "")"
        if let hit = dimensionCache[key] { return hit }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let rawW = props[kCGImagePropertyPixelWidth] as? Int,
              let rawH = props[kCGImagePropertyPixelHeight] as? Int,
              rawW > 0, rawH > 0 else { return nil }
        let orientation = props[kCGImagePropertyOrientation] as? Int ?? 1
        let dims = (5...8).contains(orientation) ? (rawH, rawW) : (rawW, rawH)
        if dimensionCache.count > 1000 { dimensionCache.removeAll(keepingCapacity: true) }
        dimensionCache[key] = dims
        return dims
    }

    private struct MappedItemCacheKey: Hashable {
        let id: UUID
        let kind: DisplayItem.Kind
        let phase: DisplayItem.Phase
        let textCount: Int
        let textHash: Int
        let detailCount: Int
        let folder: String
        let madeCount: Int
        let attachmentCount: Int
        let approvalState: DisplayItem.ApprovalState?
        let toolState: DisplayItem.ToolState
        let workedSeconds: Int?
        let queued: Bool?
        let sendNext: Bool?
        let answersCount: Int
        let asyncState: Companion.AsyncQuestionState?
        let planCount: Int
    }
    private static var mappedItemCache: [MappedItemCacheKey: (mapped: Companion.Item, cachedAt: Date, hasFiles: Bool)] = [:]

    static func item(_ item: DisplayItem, folder: String? = nil) -> Companion.Item {
        let cacheable = item.phase != .streaming
            && item.approvalState != .pending
            && item.toolState != .running
            && item.asyncQuestion?.state != .open
        var cacheKey: MappedItemCacheKey?
        if cacheable {
            var hasher = Hasher()
            hasher.combine(item.text)
            let key = MappedItemCacheKey(
                id: item.id, kind: item.kind, phase: item.phase,
                textCount: item.text.count, textHash: hasher.finalize(),
                detailCount: item.detail?.count ?? -1, folder: folder ?? "",
                madeCount: item.made?.count ?? 0, attachmentCount: item.attachments?.count ?? 0,
                approvalState: item.approvalState, toolState: item.toolState,
                workedSeconds: item.workedSeconds, queued: item.queued, sendNext: item.sendNext,
                answersCount: item.answers?.count ?? 0, asyncState: item.asyncQuestion?.state,
                planCount: item.planSteps.count
            )
            cacheKey = key
            if let hit = mappedItemCache[key] {
                if !hit.hasFiles || Date().timeIntervalSince(hit.cachedAt) < 3 {
                    return hit.mapped
                }
            }
        }
        var mapped = plainItem(item)
        // Animations a final reply points to travel with it, to play on the phone.
        if item.kind == .assistant, item.phase == .final {
            mapped.attachments += ChatSession.referencedMedia(in: item.text, folder: folder).map {
                .init(id: ChatSession.mediaID($0.path), name: $0.lastPathComponent, mediaType: "application/octet-stream", isImage: false,
                      revision: fileRevision($0))
            }
            // Screenshots and renders it names, as pictures to view.
            // Their revision changes when the file does (a render redone under the same name),
            // so the phone's saved copy is replaced.
            mapped.attachments += ChatSession.referencedImages(in: item.text, folder: folder).map {
                let dims = imageDimensions($0)
                return .init(id: ChatSession.mediaID($0.path), name: $0.lastPathComponent, mediaType: "image/" + $0.pathExtension.lowercased(), isImage: true,
                             revision: fileRevision($0), width: dims?.0, height: dims?.1)
            }
            // What the turn made that the reply didn't name (TurnOutputs), the same way.
            let made = ChatSession.madeFiles(item, folder: folder)
            mapped.attachments += made.images.map {
                let dims = imageDimensions($0)
                return .init(id: ChatSession.mediaID($0.path), name: $0.lastPathComponent, mediaType: "image/" + $0.pathExtension.lowercased(), isImage: true,
                             revision: fileRevision($0), width: dims?.0, height: dims?.1)
            }
            mapped.attachments += made.media.map {
                .init(id: ChatSession.mediaID($0.path), name: $0.lastPathComponent, mediaType: "application/octet-stream", isImage: false,
                      revision: fileRevision($0))
            }
            mapped.attachments += made.documents.map { CompanionDocuments.metadata(id: ChatSession.mediaID($0.path), url: $0) }
        }
        var documents: [(URL, UUID)] = []
        for attachment in item.attachments ?? [] where attachment.url.pathExtension.lowercased() == "pdf" {
            documents.append((attachment.url, attachment.id))
            if let index = mapped.attachments.firstIndex(where: { $0.id == attachment.id }) {
                mapped.attachments[index] = CompanionDocuments.metadata(id: attachment.id, url: attachment.url, name: attachment.name)
            }
        }
        if item.kind == .assistant {
            let parsed = CompanionDocuments.referencedWithLinks(in: item.text, folder: folder)
            for url in parsed.urls {
                let id = documents.first(where: { $0.0.resolvingSymlinksInPath() == url })?.1 ?? ChatSession.mediaID(url.path)
                if !mapped.attachments.contains(where: { $0.id == id }) {
                    mapped.attachments.append(CompanionDocuments.metadata(id: id, url: url))
                }
                documents.append((url, id))
            }
            mapped.text = CompanionDocuments.rewrite(mapped.text, links: parsed.links, documents: documents)
        } else {
            mapped.text = CompanionDocuments.rewrite(mapped.text, folder: folder, documents: documents)
        }
        // The pages Reports has open from there, with their versions.
        for (index, file) in mapped.attachments.enumerated() where ["html", "htm"].contains((file.name as NSString).pathExtension.lowercased()) {
            let path = item.attachments?.first(where: { $0.id == file.id })?.path ?? documents.first(where: { $0.1 == file.id })?.0.path
            mapped.attachments[index].report = path.flatMap { ReportLibrary.shared.id(of: $0) }
        }
        if let cacheKey {
            if mappedItemCache.count > 1000 { mappedItemCache.removeAll(keepingCapacity: true) }
            let hasFiles = !mapped.attachments.isEmpty || !documents.isEmpty
            mappedItemCache[cacheKey] = (mapped, Date(), hasFiles)
        }
        return mapped
    }

    static func reports(_ model: AppModel) -> Companion.Reports {
        let hubs = model.activeHubs
        return .init(reports: ReportLibrary.shared.reports.map { report in
            let chat = model.sessions.first { $0.id == report.chat }.map { summary($0, hubs: hubs) }
            return .init(id: report.id, title: report.title, name: (report.path as NSString).lastPathComponent,
                         chat: chat?.id, chatTitle: chat?.title, hub: chat?.hubName, space: chat?.spaceName, created: report.created,
                         versions: report.versions.map { .init(number: $0.number, at: $0.at, bytes: $0.bytes) }, pinned: report.pinned != nil)
        })
    }

    private static func plainItem(_ item: DisplayItem) -> Companion.Item {
        // Rows Chatterbox sent on its own read as a small line on the phone too.
        if item.kind == .user, item.automatic == true {
            return .init(id: item.id, kind: .notice, text: item.detail ?? "From Chatterbox", isStreaming: false, isCommentary: false,
                         toolState: nil, isPending: false, attachments: [], isQueued: false)
        }
        var text = item.text
        switch item.kind {
        case .questions:
            let asked = (item.questions ?? []).map(\.question).joined(separator: "\n")
            if !asked.isEmpty { text = asked }
        case .plan:
            text = item.planSteps.map { ($0.status == "completed" ? "✓ " : $0.status == "in_progress" ? "→ " : "○ ") + $0.step }.joined(separator: "\n")
        default:
            break
        }
        return .init(id: item.id, kind: Companion.Item.Kind(rawValue: item.kind.rawValue) ?? .notice, text: text,
                     isStreaming: item.phase == .streaming && item.kind == .assistant,
                     isCommentary: item.phase == .commentary,
                     toolState: item.kind == .tool ? item.toolState.rawValue : nil,
                     isPending: item.approvalState == .pending,
                     attachments: (item.attachments ?? []).map {
                         let dims = $0.kind == .image ? imageDimensions($0.url) : nil
                         return .init(id: $0.id, name: $0.name, mediaType: $0.mediaType, isImage: $0.kind == .image, width: dims?.0, height: dims?.1)
                     },
                     isQueued: item.queued == true,
                     sendNext: item.sendNext == true ? true : nil,
                     approval: item.kind == .approval
                        ? .init(isPlan: item.approvalStyle == .plan,
                                state: (item.approvalState ?? .expired).rawValue,
                                isScope: item.approvalStyle == .scope ? true : nil,
                                allowForSession: item.approvalStyle == .scope ? false : nil) : nil,
                     questions: item.questions?.map { q in
                         .init(id: q.id, header: q.header, question: q.question,
                               options: q.options.map { .init(label: $0.label, detail: $0.detail) },
                               multiSelect: q.multiSelect, isSecret: q.isSecret)
                     },
                     asyncQuestionState: item.asyncQuestion?.state,
                     answers: item.answers,
                     detail: item.isContextEdit ? ContextEdit.marker : (item.kind == .approval || item.kind == .shell ? item.detail.map { String($0.suffix(20_000)) } : nil),
                     planSteps: item.kind == .plan ? item.planSteps.map { .init(step: $0.step, status: $0.status) } : nil,
                     workedSeconds: item.workedSeconds)
    }
}

/// Just enough HTTP/1.1 for the app's requests.
struct HTTPRequest {
    var method: String
    var path: String
    var query: [String: String]
    var headers: [String: String]
    var body: Data
    // Assigned only from the validated loopback connection, never parsed from HTTP.
    var fromGateway = false

    enum Parse {
        /// More bytes are still coming.
        case incomplete
        /// Can never become a valid request (a bad request line or Content-Length).
        case invalid
        case request(HTTPRequest)
    }

    /// Parses a request once all of it has arrived. This runs before pairing or the token is
    /// checked, so anything malformed is rejected, never trusted.
    static func parse(_ data: Data) -> Parse {
        guard let end = data.range(of: Data("\r\n\r\n".utf8)) else { return .incomplete }
        let head = String(decoding: data[..<end.lowerBound], as: UTF8.self)
        var lines = head.components(separatedBy: "\r\n")
        let start = lines.removeFirst().split(separator: " ")
        guard start.count >= 2 else { return .invalid }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        // Only plain digits, within the request size limit ("-1", "+5", "1e3", "abc" are refused).
        let lengthText = headers["content-length"] ?? "0"
        guard !lengthText.isEmpty, lengthText.allSatisfy({ $0.isASCII && $0.isNumber }),
              let length = Int(lengthText), length <= Companion.maxRequestBytes else { return .invalid }
        let bodyStart = end.upperBound
        guard data.count - bodyStart >= length else { return .incomplete }
        let target = String(start[1])
        let components = URLComponents(string: target)
        return .request(HTTPRequest(
            method: String(start[0]), path: components?.path ?? target,
            query: Dictionary((components?.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { $1 }),
            headers: headers, body: Data(data[bodyStart..<(bodyStart + length)])))
    }
}

/// Incremental HTTP/1.1 request buffer: avoids copying partially received uploads across 64 KB
/// callbacks and parses headers only once when `\r\n\r\n` arrives.
final class HTTPRequestBuffer {
    private var bytes = Data()
    private var parsedHead: (method: String, path: String, query: [String: String], headers: [String: String], bodyStart: Int, contentLength: Int)?
    private static let headerSeparator = Data("\r\n\r\n".utf8)

    var count: Int { bytes.count }

    func append(_ data: Data) {
        bytes.append(data)
    }

    func parse() -> HTTPRequest.Parse {
        if parsedHead == nil {
            guard let end = bytes.range(of: Self.headerSeparator) else { return .incomplete }
            let head = String(decoding: bytes[..<end.lowerBound], as: UTF8.self)
            var lines = head.components(separatedBy: "\r\n")
            let start = lines.removeFirst().split(separator: " ")
            guard start.count >= 2 else { return .invalid }
            var headers: [String: String] = [:]
            for line in lines {
                guard let colon = line.firstIndex(of: ":") else { continue }
                headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            }
            let lengthText = headers["content-length"] ?? "0"
            guard !lengthText.isEmpty, lengthText.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let length = Int(lengthText), length <= Companion.maxRequestBytes else { return .invalid }
            let target = String(start[1])
            let components = URLComponents(string: target)
            let query = Dictionary((components?.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { $1 })
            parsedHead = (String(start[0]), components?.path ?? target, query, headers, end.upperBound, length)
        }
        guard let head = parsedHead else { return .incomplete }
        guard bytes.count - head.bodyStart >= head.contentLength else { return .incomplete }
        return .request(HTTPRequest(
            method: head.method, path: head.path, query: head.query, headers: head.headers,
            body: Data(bytes[head.bodyStart..<(head.bodyStart + head.contentLength)])
        ))
    }
}

struct HTTPResponse {
    var status: Int
    var contentType: String
    var body: Data
    var fileURL: URL? = nil
    var thumbnailSource: URL? = nil
    /// The longest side of a resized image, in pixels.
    var thumbnailSize = 320
    /// When resizing isn't needed (or fails), send the original file instead of an error.
    var fallbackFile = false
    /// `fileURL` is a page: it goes with its pictures, styles, fonts and scripts folded in (PagePacker).
    var packsPage = false
    var headers: [String: String] = [:]

    static func json<T: Encodable>(_ value: T) -> HTTPResponse {
        HTTPResponse(status: 200, contentType: "application/json", body: (try? Companion.encoder.encode(value)) ?? Data())
    }

    static func error(_ status: Int, _ message: String) -> HTTPResponse {
        var response = json(Companion.ErrorResponse(error: message))
        response.status = status
        return response
    }

    var data: Data {
        let reason = [200: "OK", 204: "No Content", 400: "Bad Request", 401: "Unauthorized", 403: "Forbidden", 404: "Not Found",
                      409: "Conflict", 410: "Gone", 503: "Service Unavailable"][status] ?? "Error"
        let extra = headers.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)\r\n" }.joined()
        let head = "HTTP/1.1 \(status) \(reason)\r\nContent-Type: \(contentType)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\(extra)\r\n"
        return Data(head.utf8) + body
    }
}

/// Shared, headless-safe project logo lookup used by both the Mac app (`ProjectIcons`) and the
/// background Companion server so Mac and iOS show the exact same custom or auto-detected icons.
enum ProjectIconLookup {
    /// Where chosen custom icons are kept, beside conversations (tests keep theirs apart).
    static var directory: URL {
        let base: URL
        if let dir = ProcessInfo.processInfo.environment["CHATTERBOX_DATA_DIR"], !dir.isEmpty {
            base = URL(fileURLWithPath: dir, isDirectory: true)
        } else {
            base = Flavor.current.dataDirectory
        }
        return base.appendingPathComponent("ProjectIcons", isDirectory: true)
    }

    nonisolated static func customFile(for folder: String, in directory: URL) -> URL {
        let key = SHA256.hash(data: Data(folder.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent("\(key).png")
    }

    /// Folders that hold dependencies or build output, never the project's own logo.
    nonisolated private static let skipped: Set<String> = [
        "node_modules", ".git", "build", "DerivedData", "Pods", ".build",
        "vendor", "dist", ".next", "Carthage", "wp-includes", "wp-admin",
        "plugins", "mu-plugins", "upgrade", "cache",
    ]

    /// The best logo in the folder, searched a few levels deep.
    /// When `allowSVG` is false (e.g. ImageIO / iOS serving), skips `.svg` so raster fallbacks are chosen.
    nonisolated static func detect(in folder: String, allowSVG: Bool = true) -> URL? {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: folder, isDirectory: true)
        var appIcons: [URL] = [], altAppIcons: [URL] = [], logos: [URL] = [], icons: [URL] = [], favicons: [URL] = []
        var queue: [(URL, Int)] = [(root, 0)]
        var visited = 0
        let allowedExts: Set<String> = allowSVG
            ? ["png", "jpg", "jpeg", "svg", "ico", "icns", "webp"]
            : ["png", "jpg", "jpeg", "ico", "icns", "webp"]
        while !queue.isEmpty, visited < 400 {
            let (dir, depth) = queue.removeFirst()
            visited += 1
            guard let entries = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else { continue }
            for entry in entries {
                let name = entry.lastPathComponent
                let lower = name.lowercased()
                let isDirectory = (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                if isDirectory {
                    if lower == "appicon.appiconset" {
                        appIcons += largestImage(in: entry).map { [$0] } ?? []
                        continue
                    }
                    if (lower.hasSuffix(".appiconset") || lower.hasSuffix(".iconset")), !lower.contains("dev") {
                        altAppIcons += largestImage(in: entry).map { [$0] } ?? []
                        continue
                    }
                    if depth < 4, !skipped.contains(name) { queue.append((entry, depth + 1)) }
                    continue
                }
                let ext = entry.pathExtension.lowercased()
                guard allowedExts.contains(ext) else { continue }
                let base = (lower as NSString).deletingPathExtension
                if base == "logo" || base.hasPrefix("logo-") || base.hasPrefix("logo_")
                    || base.hasSuffix("-logo") || base.hasSuffix("_logo")
                    || base == "icon" || base == "app-icon" || base == "app_icon" || base == "appicon" {
                    logos.append(entry)
                } else if base.hasPrefix("icon-") || base.hasPrefix("icon_")
                    || base.hasSuffix("-icon") || base.hasSuffix("_icon")
                    || base == "site-icon" || base.hasPrefix("site-icon-") {
                    icons.append(entry)
                } else if base == "favicon" || base.hasPrefix("favicon-") || base.hasPrefix("favicon_")
                    || base.hasPrefix("apple-touch-icon") {
                    favicons.append(entry)
                }
            }
        }
        // Shallower first, then the biggest file of the kind.
        func best(_ urls: [URL]) -> URL? {
            urls.min { a, b in
                let da = a.pathComponents.count, db = b.pathComponents.count
                if da != db { return da < db }
                return fileSize(a) > fileSize(b)
            }
        }
        return appIcons.max { fileSize($0) < fileSize($1) }
            ?? altAppIcons.max { fileSize($0) < fileSize($1) }
            ?? best(logos) ?? best(icons) ?? best(favicons)
    }

    nonisolated private static func largestImage(in folder: URL) -> URL? {
        ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .filter { ["png", "jpg", "jpeg"].contains($0.pathExtension.lowercased()) }
            .max { fileSize($0) < fileSize($1) }
    }

    nonisolated private static func fileSize(_ url: URL) -> Int {
        (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
    }

    nonisolated static func revisionKey(for url: URL) -> String? {
        guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
              let size = values.fileSize, size > 0 else { return nil }
        let mtime = Int64((values.contentModificationDate?.timeIntervalSince1970 ?? 0) * 1000)
        let raw = "\(url.path)|\(mtime)|\(size)"
        return SHA256.hash(data: Data(raw.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }
}

/// Caches detected raster project icon URLs for Companion API responses so `GET /v1/chats`
/// never blocks the main actor scanning project directories.
@MainActor
final class CompanionProjectIconCache {
    static let shared = CompanionProjectIconCache()
    private var detected: [String: URL?] = [:]
    private var warming: Set<String> = []

    func warm(_ folders: [String]) async {
        let missing = Array(Set(folders)).filter { detected[$0] == nil && !warming.contains($0) }
        guard !missing.isEmpty else { return }
        missing.forEach { warming.insert($0) }
        let results = await Task.detached(priority: .utility) { () -> [(String, URL?)] in
            missing.map { folder in (folder, ProjectIconLookup.detect(in: folder, allowSVG: false)) }
        }.value
        for (folder, url) in results {
            detected[folder] = url
            warming.remove(folder)
        }
    }

    func iconInfo(for folder: String?) -> (url: URL, key: String)? {
        guard let folder else { return nil }
        let custom = ProjectIconLookup.customFile(for: folder, in: ProjectIconLookup.directory)
        if let key = ProjectIconLookup.revisionKey(for: custom) {
            return (custom, key)
        }
        if let cached = detected[folder], let url = cached, let key = ProjectIconLookup.revisionKey(for: url) {
            return (url, key)
        }
        return nil
    }
}

/// Headless-safe CDP proxy inside `chatterboxd` / `CompanionServer` so paired iPhones and iPads
/// can view and control the persistent headless `agent-browser` over Wi-Fi or Tailscale without
/// ever exposing Chrome's loopback CDP port to the network. Streams only while a phone polls
/// `/v1/browser/frame`, and automatically stops screencasting on detach or 15 s idle.
@MainActor
final class DaemonBrowserBridge {
    static let shared = DaemonBrowserBridge()

    struct RawTab: Decodable {
        let id: String
        let title: String
        let url: String
        let type: String?
        let webSocketDebuggerUrl: String?
    }

    private struct StateFile: Decodable {
        let pid: Int32?
        let port: UInt16?
        let mode: String?
    }

    private struct SiteRecord: Decodable {
        let name: String?
        let url: String?
    }

    private var wsTask: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var idleWatchTask: Task<Void, Never>?
    private var connectedTabID: String?
    private var selectedTabID: String?
    private var currentURL = ""
    private var currentTitle = ""
    private var canGoBack = false
    private var canGoForward = false
    private var viewportWidth = 1440
    private var viewportHeight = 960
    /// How far Chrome shrank (or zoomed) the page to fit: 0.4 for a page that isn't made for phones.
    private var pageScale = 1.0
    /// While Chrome takes a screenshot it doubles the page's size (at 2×), for its frames and for
    /// where taps land. So input waits for one to finish, its frames are skipped, and it keeps clear
    /// of a press. Cut off by a navigation, it never answers and the page stays doubled: see
    /// `repairAfterScreenshot`.
    private var screenshot: Int?
    /// The last live frame, to tell a page that changed from Chrome sending the same picture again
    /// (it does after every screenshot, which used to bring on the next one, without end).
    private var lastLiveFrame: String?
    private var pressing = false
    private var pressedAt = Date.distantPast
    /// When the page last left a touch unanswered: the next taps don't wait on it all over again.
    private var foundBusy = Date.distantPast
    private struct ViewportEmulation: Equatable {
        var width: Int
        var height: Int
        var mobile: Bool
        var dpr: Double
    }
    private var desiredViewport: ViewportEmulation?
    private var appliedModeByTab: [String: Bool] = [:]
    private static let mobileUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_3 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.3 Mobile/15E148 Safari/604.1"
    private var latestFrame: Data?
    private var latestFrameContentType = "image/jpeg"
    private var frameSeq = 0
    private var frameDecodeTicket = 0
    private var appliedDecodeTicket = 0
    private var settleCaptureTask: Task<Void, Never>?
    var viewedTabID: String? { Date().timeIntervalSince(lastActivity) < 20 ? selectedTabID : nil }
    private var lastViewed: (id: String, time: Date)?
    private var lastActivity = Date.distantPast
    private var nextMessageID = 1
    private var pendingCalls: [Int: CheckedContinuation<[String: Any], Error>] = [:]
    private var frameWaiters: [(id: UUID, after: Int, cont: CheckedContinuation<Bool, Never>)] = []
    private var stagedLogin: BrowserCredentialHelper.StagedCapture? = nil
    private var presentedLogin: BrowserCredentialHelper.StagedCapture? = nil
    private var pendingLoginPrompt: Companion.BrowserPendingLogin? = nil
    private var lastUsernameByHost: [String: String] = [:]
    private var loginPromptTask: Task<Void, Never>? = nil

    private let urlSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 4
        cfg.timeoutIntervalForResource = 10
        return URLSession(configuration: cfg)
    }()

    var browserRoot: URL {
        if let dir = ProcessInfo.processInfo.environment["CHATTERBOX_BROWSER_DIR"], !dir.isEmpty {
            return URL(fileURLWithPath: dir, isDirectory: true)
        }
        if let dataDir = ProcessInfo.processInfo.environment["CHATTERBOX_DATA_DIR"], !dataDir.isEmpty {
            return URL(fileURLWithPath: dataDir, isDirectory: true).appendingPathComponent("AgentBrowser", isDirectory: true)
        }
        return Flavor.current.agentBrowserDirectory
    }

    private var stateFileURL: URL { browserRoot.appendingPathComponent("state.json") }
    private var sitesFileURL: URL { browserRoot.appendingPathComponent("sites.json") }
    private var sessionTabsFileURL: URL { browserRoot.appendingPathComponent("session-tabs.json") }
    private var groupStore: BrowserTabGroupStore { BrowserTabGroupStore(browserRoot: browserRoot) }

    private func tabID(forSession chatID: String, liveIDs: Set<String>) -> String? {
        guard !chatID.isEmpty else { return nil }
        return groupStore.primaryTabID(forSession: chatID, liveIDs: liveIDs)
    }

    private var activePort: UInt16 {
        if let env = ProcessInfo.processInfo.environment["CHATTERBOX_BROWSER_PORT"], let p = UInt16(env) { return p }
        if let data = try? Data(contentsOf: stateFileURL),
           let parsed = try? JSONDecoder().decode(StateFile.self, from: data),
           let port = parsed.port {
            return port
        }
        return Flavor.current.agentBrowserPort
    }

    var baseHTTPURL: String { "http://127.0.0.1:\(activePort)" }

    func handle(_ request: HTTPRequest, onSecretSaved: (() -> Void)? = nil) async -> HTTPResponse {
        let parts = request.path.split(separator: "/").map(String.init)
        guard parts.count >= 3, parts[0] == "v1", parts[1] == "browser" else {
            return .error(404, "Not found")
        }
        switch (request.method, parts[2]) {
        case ("GET", "status"):
            return .json(await buildStatus(preferredChatID: request.query["chat"]))
        case ("GET", "frame"):
            let after = request.query["after"].flatMap(Int.init) ?? 0
            let wantedTab = request.query["tab"]
            return await serveFrame(after: after, wantedTab: wantedTab)
        case ("POST", "start"):
            let body = try? Companion.decoder.decode(Companion.BrowserStartRequest.self, from: request.body)
            do {
                try await runAgentBrowser(arguments: ["open", body?.url ?? "about:blank"], chatID: body?.chatID)
                let status = await buildStatus(preferredChatID: body?.chatID)
                return .json(status)
            } catch {
                return .error(500, error.localizedDescription)
            }
        case ("POST", "detach"):
            detach()
            return .json(Companion.BrowserActionResponse(ok: true))
        case ("POST", "viewport"):
            guard let req = try? Companion.decoder.decode(Companion.BrowserViewportRequest.self, from: request.body) else {
                return .error(400, "Bad browser viewport.")
            }
            return await handleViewport(req)
        case ("POST", "action"):
            guard let action = try? Companion.decoder.decode(Companion.BrowserActionRequest.self, from: request.body) else {
                return .error(400, "Bad browser action.")
            }
            return await handleAction(action)
        case ("POST", "save-secret"):
            guard let req = try? Companion.decoder.decode(Companion.BrowserSaveSecretRequest.self, from: request.body) else {
                return .error(400, "Bad save-secret request.")
            }
            return await handleSaveSecret(req, onSecretSaved: onSecretSaved)
        case ("POST", "dismiss-secret"):
            let req = (try? Companion.decoder.decode(Companion.BrowserDismissSecretRequest.self, from: request.body))
                ?? Companion.BrowserDismissSecretRequest()
            return await handleDismissSecret(req)
        default:
            return .error(404, "Not found")
        }
    }

    private func loadSavedSites() -> [Companion.BrowserSite] {
        var merged: [String: Companion.BrowserSite] = [
            "reviewstudio": Companion.BrowserSite(id: "reviewstudio", name: "ReviewStudio", url: "https://app.reviewstudio.com"),
        ]
        if let data = try? Data(contentsOf: sitesFileURL),
           let raw = try? JSONDecoder().decode([String: SiteRecord].self, from: data) {
            for (id, rec) in raw {
                guard let url = rec.url, !url.isEmpty else { continue }
                let label = (rec.name?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? id
                merged[id] = Companion.BrowserSite(id: id, name: label, url: url)
            }
        }
        return merged.values.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    func fetchRawTabs() async -> [RawTab]? {
        guard let url = URL(string: "\(baseHTTPURL)/json/list") else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 2.0
        guard let (data, resp) = try? await urlSession.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let decoded = try? JSONDecoder().decode([RawTab].self, from: data) else {
            return nil
        }
        return decoded.filter { ($0.type ?? "page") == "page" && $0.webSocketDebuggerUrl != nil }
    }

    func readBrowserMode(running: Bool) -> String {
        guard running else { return "stopped" }
        if let data = try? Data(contentsOf: stateFileURL),
           let parsed = try? JSONDecoder().decode(StateFile.self, from: data),
           let mode = parsed.mode, !mode.isEmpty {
            return mode
        }
        return "headless"
    }

    private func buildStatus(preferredChatID: String? = nil) async -> Companion.BrowserStatus {
        let saved = loadSavedSites()
        guard var rawTabs = await fetchRawTabs() else {
            if wsTask != nil { detach() }
            let stoppedGroups = groupStore.loadGroups().map { g -> Companion.BrowserTabGroup in
                var copy = g
                copy.tabIDs = []
                copy.activeTabID = nil
                return copy
            }
            return Companion.BrowserStatus(
                isRunning: false, mode: "stopped", tabs: [], selectedTabID: nil,
                currentURL: "", currentTitle: "", canGoBack: false, canGoForward: false,
                viewportWidth: 1440, viewportHeight: 960, savedSites: saved, frameSeq: frameSeq,
                groups: stoppedGroups
            )
        }
        var live = rawTabs.map { BrowserTabGroupStore.LiveTab(id: $0.id, title: $0.title, url: $0.url) }
        var groups = groupStore.reconcile(liveTabs: live)

        // On-demand restore when opening Agent Browser for a session whose group has saved URLs
        // from before a Chrome restart.
        if let preferredChatID, !preferredChatID.isEmpty,
           let sessionGroup = groupStore.groupForSession(preferredChatID, in: groups),
           sessionGroup.isRestorable {
            if await restoreGroupSavedTabs(sessionGroup.id, liveTabs: rawTabs) != nil,
               let refreshed = await fetchRawTabs() {
                rawTabs = refreshed
                live = rawTabs.map { BrowserTabGroupStore.LiveTab(id: $0.id, title: $0.title, url: $0.url) }
                groups = groupStore.reconcile(liveTabs: live)
            }
        }

        let tabs = rawTabs.map { Companion.BrowserTab(id: $0.id, title: $0.title, url: $0.url) }
        let liveIDs = Set(rawTabs.map(\.id))
        let sessionMatch: RawTab? = {
            guard let preferredChatID, let mapped = tabID(forSession: preferredChatID, liveIDs: liveIDs) else { return nil }
            return rawTabs.first(where: { $0.id == mapped })
        }()
        let activeTab = sessionMatch ?? rawTabs.first(where: { $0.id == selectedTabID }) ?? rawTabs.first
        if let activeTab {
            if sessionMatch != nil && selectedTabID != activeTab.id {
                selectedTabID = activeTab.id
                if connectedTabID != nil && connectedTabID != activeTab.id {
                    _ = await ensureConnected(preferredTabID: activeTab.id)
                }
            } else {
                selectedTabID = activeTab.id
            }
            if connectedTabID != activeTab.id {
                currentURL = activeTab.url
                currentTitle = activeTab.title
            }
        } else {
            selectedTabID = nil
        }
        return Companion.BrowserStatus(
            isRunning: true,
            mode: readBrowserMode(running: true),
            tabs: tabs,
            selectedTabID: selectedTabID,
            currentURL: currentURL,
            currentTitle: currentTitle,
            canGoBack: canGoBack,
            canGoForward: canGoForward,
            viewportWidth: viewportWidth,
            viewportHeight: viewportHeight,
            isMobileViewport: desiredViewport?.mobile,
            savedSites: saved,
            frameSeq: frameSeq,
            groups: groups,
            pendingLogin: pendingLoginPrompt
        )
    }

    func createChromeTab(url targetURL: String) async -> String? {
        // Everything encoded: Chrome takes the address to end at a bare "&" or "#".
        let encoded = targetURL.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "about:blank"
        if let endpoint = URL(string: "\(baseHTTPURL)/json/new?\(encoded)") {
            var req = URLRequest(url: endpoint)
            req.httpMethod = "PUT"
            if let (data, resp) = try? await urlSession.data(for: req),
               (resp as? HTTPURLResponse)?.statusCode == 200,
               let tab = try? JSONDecoder().decode(RawTab.self, from: data) {
                return tab.id
            }
        }
        if await ensureConnected(),
           let res = try? await sendCDP("Target.createTarget", params: ["url": targetURL]),
           let id = res["targetId"] as? String {
            return id
        }
        return nil
    }

    private func restoreGroupSavedTabs(_ groupID: String, liveTabs: [RawTab]) async -> String? {
        guard let g = groupStore.loadGroups().first(where: { $0.id == groupID }), !g.savedTabs.isEmpty else { return nil }
        let claimed = Set(groupStore.loadGroups().flatMap(\.tabIDs))
        let reusableBlank = liveTabs.first { !claimed.contains($0.id) && BrowserTabGroupStore.isBlankURL($0.url) }
        var created: [BrowserTabGroupStore.LiveTab] = []
        for (idx, saved) in g.savedTabs.enumerated() {
            if idx == 0, let blank = reusableBlank {
                if await ensureConnected(preferredTabID: blank.id) {
                    _ = try? await sendCDP("Page.navigate", params: ["url": saved.url])
                    created.append(.init(id: blank.id, title: saved.title, url: saved.url))
                    continue
                }
            }
            if let id = await createChromeTab(url: saved.url) {
                created.append(.init(id: id, title: saved.title, url: saved.url))
            }
        }
        guard !created.isEmpty else { return nil }
        _ = groupStore.markRestored(groupID: groupID, createdTabs: created)
        if let first = created.first {
            selectedTabID = first.id
            _ = await ensureConnected(preferredTabID: first.id)
        }
        try? await Task.sleep(for: .milliseconds(160))
        return created.first?.id
    }

    private func touchActivity() {
        lastActivity = Date()
        if idleWatchTask == nil {
            idleWatchTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(5))
                    guard !Task.isCancelled, let self else { break }
                    if self.wsTask != nil, Date().timeIntervalSince(self.lastActivity) > 15 {
                        self.detach()
                        break
                    }
                }
            }
        }
    }

    private func ensureConnected(preferredTabID: String? = nil) async -> Bool {
        touchActivity()
        if wsTask != nil, let connected = connectedTabID,
           (preferredTabID == nil || preferredTabID == connected),
           (selectedTabID == nil || selectedTabID == connected) {
            if lastViewed?.id != connected || Date().timeIntervalSince(lastViewed?.time ?? .distantPast) > 10 {
                lastViewed = (connected, Date())
                BrowserHousekeeping.shared.viewed(connected, onMac: false)
            }
            return true
        }
        guard let rawTabs = await fetchRawTabs() else {
            detach()
            return false
        }
        let target = preferredTabID.flatMap { id in rawTabs.first { $0.id == id } }
            ?? selectedTabID.flatMap { id in rawTabs.first { $0.id == id } }
            ?? rawTabs.first
        guard let target, let wsString = target.webSocketDebuggerUrl, let wsURL = URL(string: wsString) else {
            detach()
            return false
        }
        if lastViewed?.id != target.id || Date().timeIntervalSince(lastViewed?.time ?? .distantPast) > 10 {
            lastViewed = (target.id, Date())
            BrowserHousekeeping.shared.viewed(target.id, onMac: false)
        }
        if connectedTabID == target.id, wsTask != nil { return true }

        if let old = wsTask {
            let stop = #"{"id":999997,"method":"Page.stopScreencast","params":{}}"#
            try? await old.send(.string(stop))
        }
        tearDownSocket(clearFrame: true)

        selectedTabID = target.id
        connectedTabID = target.id
        currentURL = target.url
        currentTitle = target.title

        let task = urlSession.webSocketTask(with: wsURL)
        task.maximumMessageSize = 32 * 1024 * 1024
        wsTask = task
        task.resume()
        startReceiveLoop(for: task, tabID: target.id)

        do {
            _ = try await sendCDP("Page.enable")
            _ = try? await sendCDP("Runtime.enable")
            _ = try? await sendCDP("Runtime.addBinding", params: ["name": BrowserCredentialHelper.bindingName])
            _ = try? await sendCDP("Page.addScriptToEvaluateOnNewDocument", params: ["source": BrowserCredentialHelper.captureScript])
            _ = try? await sendCDP("Runtime.evaluate", params: ["expression": BrowserCredentialHelper.captureScript, "silent": true])
            _ = try? await sendCDP("Emulation.setFocusEmulationEnabled", params: ["enabled": true])
            if desiredViewport != nil {
                await applyViewportEmulation(reloadIfModeChanged: true)
            } else {
                _ = try await sendCDP("Page.startScreencast", params: [
                    "format": "jpeg",
                    "quality": 90,
                    "maxWidth": 2560,
                    "maxHeight": 2560,
                    "everyNthFrame": 1,
                ])
            }
            await refreshNavigationHistory()
            // Capture an immediate initial frame so static background tabs render right away on switch
            // without calling Page.bringToFront (which would pop a desktop Chrome window on macOS).
            if latestFrame == nil, connectedTabID == target.id {
                await captureInitialFrame(forTabID: target.id)
            }
            return true
        } catch {
            tearDownSocket(clearFrame: true)
            return false
        }
    }

    private func handleViewport(_ req: Companion.BrowserViewportRequest) async -> HTTPResponse {
        touchActivity()
        let w = min(1920, max(280, req.width))
        let h = min(2200, max(240, req.height))
        let dpr = min(3.0, max(1.0, req.deviceScaleFactor ?? 2.0))
        let next = ViewportEmulation(width: w, height: h, mobile: req.mobile, dpr: dpr)
        let changed = desiredViewport != next
        desiredViewport = next
        viewportWidth = w
        viewportHeight = h
        guard await ensureConnected() else {
            return .json(Companion.BrowserActionResponse(ok: true, status: await buildStatus()))
        }
        if changed || appliedModeByTab[connectedTabID ?? ""] != next.mobile {
            await applyViewportEmulation(reloadIfModeChanged: req.reloadIfModeChanged ?? true)
        }
        return .json(Companion.BrowserActionResponse(ok: true, status: await buildStatus()))
    }

    private static func metrics(_ vp: ViewportEmulation) -> [String: Any] {
        ["width": vp.width, "height": vp.height, "deviceScaleFactor": vp.dpr, "mobile": vp.mobile,
         "screenWidth": vp.width, "screenHeight": vp.height]
    }

    /// The page went elsewhere while Chrome took its picture: that screenshot never answers, and every
    /// tap after it lands in the wrong place until the page's size is set again.
    private func repairAfterScreenshot() {
        guard let id = screenshot else { return }
        screenshot = nil
        if let vp = desiredViewport { sendCDPFireAndForget("Emulation.setDeviceMetricsOverride", params: Self.metrics(vp)) }
        pendingCalls.removeValue(forKey: id)?.resume(throwing: CancellationError())
        if let connectedTabID { scheduleSettlePNG(forTabID: connectedTabID, after: .milliseconds(1200)) }
    }

    private func applyViewportEmulation(reloadIfModeChanged: Bool) async {
        // A size set while Chrome takes a picture is undone when it finishes.
        let start = Date()
        while screenshot != nil, Date().timeIntervalSince(start) < 1 { try? await Task.sleep(for: .milliseconds(10)) }
        guard let vp = desiredViewport, let tabID = connectedTabID, wsTask != nil else { return }
        let previousMobile = appliedModeByTab[tabID]
        viewportWidth = vp.width
        viewportHeight = vp.height
        _ = try? await sendCDP("Emulation.setDeviceMetricsOverride", params: Self.metrics(vp))
        _ = try? await sendCDP("Emulation.setTouchEmulationEnabled", params: [
            "enabled": vp.mobile,
            "maxTouchPoints": vp.mobile ? 5 : 1,
        ])
        if vp.mobile {
            _ = try? await sendCDP("Emulation.setUserAgentOverride", params: [
                "userAgent": Self.mobileUserAgent,
                "platform": "iPhone",
                "userAgentMetadata": [
                    "mobile": true,
                    "platform": "iOS",
                    "platformVersion": "18.3.0",
                    "model": "iPhone",
                    "architecture": "",
                ],
            ])
        } else {
            _ = try? await sendCDP("Emulation.setUserAgentOverride", params: [
                "userAgent": "",
                "platform": "MacIntel",
            ])
        }
        appliedModeByTab[tabID] = vp.mobile

        let maxW = min(2560, max(vp.width, Int((Double(vp.width) * vp.dpr).rounded())))
        let maxH = min(2560, max(vp.height, Int((Double(vp.height) * vp.dpr).rounded())))
        _ = try? await sendCDP("Page.stopScreencast")
        _ = try? await sendCDP("Page.startScreencast", params: [
            "format": "jpeg",
            "quality": 90,
            "maxWidth": maxW,
            "maxHeight": maxH,
            "everyNthFrame": 1,
        ])

        let modeChanged = previousMobile != vp.mobile
        let url = currentURL.lowercased()
        let reloadable = !url.isEmpty && !url.hasPrefix("about:") && !url.hasPrefix("chrome:")
        if reloadIfModeChanged && modeChanged && reloadable {
            _ = try? await sendCDP("Page.reload", params: ["ignoreCache": false])
        }
        // Force a fresh frame quickly after resize so static pages redraw at the new viewport immediately.
        let seqBefore = frameSeq
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(160))
            guard let self, self.connectedTabID == tabID, self.frameSeq == seqBefore else { return }
            await self.captureInitialFrame(forTabID: tabID)
        }
    }

    private func captureInitialFrame(forTabID tabID: String) async {
        // A screenshot doesn't say how far the page is shrunk, as the live frames do. (Page.getLayoutMetrics
        // counts the screen's density in its scale, so it's the page that's asked.)
        if connectedTabID == tabID,
           let reply = try? await sendCDP("Runtime.evaluate", params: ["expression": "window.visualViewport?.scale ?? 1", "returnByValue": true]),
           connectedTabID == tabID, let scale = (reply["result"] as? [String: Any])?["value"] as? Double, scale > 0 {
            pageScale = scale
        }
        // One at a time, and never under a press.
        while screenshot != nil || pressing || Date().timeIntervalSince(pressedAt) < 0.2 {
            guard connectedTabID == tabID, !Task.isCancelled else { return }
            try? await Task.sleep(for: .milliseconds(20))
        }
        guard connectedTabID == tabID else { return }
        let id = nextMessageID   // the one sendCDP gives it
        screenshot = id
        let shot = try? await sendCDP("Page.captureScreenshot", params: ["format": "png"], atMost: .seconds(1))
        if screenshot == id {
            if shot == nil { repairAfterScreenshot() } else { screenshot = nil }
        }
        guard let res = shot, connectedTabID == tabID,
              let b64 = res["data"] as? String else { return }
        frameDecodeTicket += 1
        let ticket = frameDecodeTicket
        let png = await Task.detached(priority: .userInitiated) { Data(base64Encoded: b64) }.value
        guard let png, connectedTabID == tabID, ticket >= appliedDecodeTicket else { return }
        appliedDecodeTicket = ticket
        latestFrame = png
        latestFrameContentType = "image/png"
        frameSeq += 1
        notifyFrameWaiters()
    }

    /// Captures a lossless PNG frame shortly after motion settles so text stays razor-sharp while reading on phone.
    private func scheduleSettlePNG(forTabID tabID: String, after delay: Duration = .milliseconds(350)) {
        settleCaptureTask?.cancel()
        let seqAtSchedule = frameSeq
        settleCaptureTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self, self.connectedTabID == tabID, self.frameSeq == seqAtSchedule else { return }
            await self.captureInitialFrame(forTabID: tabID)
        }
    }

    private func serveFrame(after: Int, wantedTab: String?) async -> HTTPResponse {
        // Never let a stale in-flight frame poll override an explicit selectTab/newTab switch.
        let preferred = selectedTabID == nil ? wantedTab : nil
        guard await ensureConnected(preferredTabID: preferred) else {
            return .error(404, "Agent Browser is stopped.")
        }
        if let frame = latestFrame, frameSeq > after {
            return frameResponse(frame)
        }
        let gotFrame = await waitForFrame(after: after, timeoutSeconds: 2.2)
        if gotFrame, let frame = latestFrame, frameSeq > after {
            return frameResponse(frame)
        }
        var headers: [String: String] = [
            "X-Frame-Seq": "\(frameSeq)",
            "X-Viewport-Width": "\(viewportWidth)",
            "X-Viewport-Height": "\(viewportHeight)",
        ]
        if let connectedTabID { headers["X-Tab-ID"] = connectedTabID }
        return HTTPResponse(status: 204, contentType: "application/octet-stream", body: Data(), headers: headers)
    }

    private func frameResponse(_ data: Data) -> HTTPResponse {
        var headers: [String: String] = [
            "X-Frame-Seq": "\(frameSeq)",
            "X-Viewport-Width": "\(viewportWidth)",
            "X-Viewport-Height": "\(viewportHeight)",
            "Cache-Control": "no-store",
        ]
        if let connectedTabID { headers["X-Tab-ID"] = connectedTabID }
        return HTTPResponse(status: 200, contentType: latestFrameContentType, body: data, headers: headers)
    }

    private func waitForFrame(after: Int, timeoutSeconds: Double) async -> Bool {
        if frameSeq > after, latestFrame != nil { return true }
        let token = UUID()
        return await withCheckedContinuation { cont in
            frameWaiters.append((token, after, cont))
            Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(Int(timeoutSeconds * 1000)))
                guard let self else { return }
                if let idx = self.frameWaiters.firstIndex(where: { $0.id == token }) {
                    let waiter = self.frameWaiters.remove(at: idx)
                    waiter.cont.resume(returning: false)
                }
            }
        }
    }

    private func notifyFrameWaiters() {
        var remaining: [(id: UUID, after: Int, cont: CheckedContinuation<Bool, Never>)] = []
        for waiter in frameWaiters {
            if frameSeq > waiter.after {
                waiter.cont.resume(returning: true)
            } else {
                remaining.append(waiter)
            }
        }
        frameWaiters = remaining
    }

    func detach() {
        idleWatchTask?.cancel()
        idleWatchTask = nil
        clearPendingCredentials()
        let hadEmulation = desiredViewport != nil
        desiredViewport = nil
        appliedModeByTab.removeAll()
        viewportWidth = 1440
        viewportHeight = 960
        let taskToClose = wsTask
        tearDownSocket(clearFrame: true)
        if let taskToClose {
            Task.detached(priority: .utility) {
                if hadEmulation {
                    let clearMetrics = #"{"id":999994,"method":"Emulation.clearDeviceMetricsOverride","params":{}}"#
                    let clearTouch = #"{"id":999995,"method":"Emulation.setTouchEmulationEnabled","params":{"enabled":false}}"#
                    let clearUA = #"{"id":999996,"method":"Emulation.setUserAgentOverride","params":{"userAgent":""}}"#
                    try? await taskToClose.send(.string(clearMetrics))
                    try? await taskToClose.send(.string(clearTouch))
                    try? await taskToClose.send(.string(clearUA))
                }
                let stop = #"{"id":999999,"method":"Page.stopScreencast","params":{}}"#
                try? await taskToClose.send(.string(stop))
                try? await Task.sleep(for: .milliseconds(40))
                taskToClose.cancel(with: .normalClosure, reason: nil)
            }
        }
    }

    private func tearDownSocket(clearFrame: Bool) {
        receiveTask?.cancel()
        receiveTask = nil
        wsTask?.cancel(with: .normalClosure, reason: nil)
        wsTask = nil
        connectedTabID = nil
        let pending = pendingCalls
        pendingCalls.removeAll()
        for (_, cont) in pending { cont.resume(throwing: CancellationError()) }
        let waiters = frameWaiters
        frameWaiters.removeAll()
        for w in waiters { w.cont.resume(returning: false) }
        settleCaptureTask?.cancel()
        settleCaptureTask = nil
        pressing = false
        screenshot = nil
        lastLiveFrame = nil
        if clearFrame { latestFrame = nil; pageScale = 1 }
    }

    private func startReceiveLoop(for task: URLSessionWebSocketTask, tabID: String) {
        receiveTask?.cancel()
        receiveTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    let msg = try await task.receive()
                    guard !Task.isCancelled, let self, self.wsTask === task else { break }
                    let raw: Data
                    switch msg {
                    case .string(let s): raw = Data(s.utf8)
                    case .data(let d): raw = d
                    @unknown default: continue
                    }
                    self.handleCDPMessage(raw, tabID: tabID)
                } catch {
                    guard !Task.isCancelled, let self, self.wsTask === task else { break }
                    self.tearDownSocket(clearFrame: false)
                    break
                }
            }
        }
    }

    private func handleCDPMessage(_ data: Data, tabID: String) {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        if let id = obj["id"] as? Int, let cont = pendingCalls.removeValue(forKey: id) {
            if let err = obj["error"] as? [String: Any] {
                let msg = (err["message"] as? String) ?? "CDP error"
                cont.resume(throwing: NSError(domain: "DaemonBrowserBridge", code: -1, userInfo: [NSLocalizedDescriptionKey: msg]))
            } else {
                cont.resume(returning: (obj["result"] as? [String: Any]) ?? [:])
            }
            return
        }
        guard let method = obj["method"] as? String else { return }
        let params = (obj["params"] as? [String: Any]) ?? [:]
        switch method {
        case "Page.screencastFrame":
            guard let sessionId = params["sessionId"] as? Int,
                  let b64 = params["data"] as? String else { return }
            sendCDPFireAndForget("Page.screencastFrameAck", params: ["sessionId": sessionId])
            // A frame of the page while a screenshot (this one's or an agent's) has it at another size.
            if screenshot != nil { return }
            if let vp = desiredViewport, vp.dpr > 1, let w = (params["metadata"] as? [String: Any])?["deviceWidth"] as? Double,
               abs(w - Double(vp.width) * vp.dpr) < 2 { return }
            if let meta = params["metadata"] as? [String: Any] {
                if let w = meta["deviceWidth"] as? Double, w > 0 { viewportWidth = Int(w.rounded()) }
                if let h = meta["deviceHeight"] as? Double, h > 0 { viewportHeight = Int(h.rounded()) }
                if let scale = meta["pageScaleFactor"] as? Double, scale > 0 { pageScale = scale }
            }
            if latestFrame != nil, b64 == lastLiveFrame { return }
            lastLiveFrame = b64
            frameDecodeTicket += 1
            let ticket = frameDecodeTicket
            Task { @MainActor [weak self] in
                guard let jpeg = await Task.detached(priority: .userInitiated, operation: { Data(base64Encoded: b64) }).value else { return }
                guard let self, self.connectedTabID == tabID, ticket >= self.appliedDecodeTicket else { return }
                self.appliedDecodeTicket = ticket
                self.latestFrame = jpeg
                self.latestFrameContentType = "image/jpeg"
                self.frameSeq += 1
                self.notifyFrameWaiters()
                self.scheduleSettlePNG(forTabID: tabID)
            }
        case "Page.javascriptDialogOpening":
            // Nothing here can show the page's own pop-up, and the page is frozen (every tap lost)
            // until it's answered. Closing it never agrees to anything: an alert's OK, or Cancel.
            sendCDPFireAndForget("Page.handleJavaScriptDialog", params: ["accept": (params["type"] as? String) == "alert"])
        case "Page.frameNavigated":
            if let frame = params["frame"] as? [String: Any], frame["parentId"] == nil,
               let url = frame["url"] as? String {
                repairAfterScreenshot()
                currentURL = url
                handleNavigationForStagedLogin(url: url)
                Task { await refreshNavigationHistory() }
            }
        case "Page.navigatedWithinDocument":
            if let url = params["url"] as? String {
                currentURL = url
                handleNavigationForStagedLogin(url: url)
                Task { await refreshNavigationHistory() }
            }
        case "Page.loadEventFired":
            sendCDPFireAndForget("Runtime.evaluate", params: ["expression": BrowserCredentialHelper.captureScript, "silent": true])
            Task { await refreshNavigationHistory() }
        case "Runtime.bindingCalled":
            if (params["name"] as? String) == BrowserCredentialHelper.bindingName,
               let payload = params["payload"] as? String {
                handleCredentialBindingPayload(payload)
            }
        default:
            break
        }
    }

    private func clearPendingCredentials() {
        loginPromptTask?.cancel()
        loginPromptTask = nil
        stagedLogin = nil
        presentedLogin = nil
        pendingLoginPrompt = nil
    }

    private func handleCredentialBindingPayload(_ payload: String) {
        guard let data = payload.data(using: .utf8),
              let event = try? JSONDecoder().decode(BrowserCredentialHelper.CapturedEvent.self, from: data) else {
            return
        }
        let rawURL = event.url ?? currentURL
        let rawHost = event.host ?? URL(string: rawURL)?.host ?? ""
        let host = BrowserCredentialHelper.normalizeHost(rawHost)
        guard !host.isEmpty else { return }
        let slugKey = BrowserCredentialHelper.siteSlug(forHost: host)
        let hostKey = slugKey.isEmpty ? host : slugKey

        let trimmedUser = (event.username ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedUser.isEmpty {
            lastUsernameByHost[hostKey] = trimmedUser
        }

        guard event.kind == "submit" else { return }
        guard !BrowserCredentialHelper.isNeverSaveHost(host) else { return }
        guard let password = event.password, password.count >= 4 else { return }

        let resolvedUsername = trimmedUser.isEmpty ? (lastUsernameByHost[hostKey] ?? "") : trimmedUser
        stagedLogin = BrowserCredentialHelper.StagedCapture(
            host: host,
            originURL: BrowserCredentialHelper.originURL(from: rawURL),
            loginURL: rawURL,
            pageTitle: (event.title?.isEmpty == false ? event.title! : currentTitle),
            username: resolvedUsername,
            password: password
        )
        scheduleStagedLoginPromotion(delayMilliseconds: 1400)
    }

    private func handleNavigationForStagedLogin(url: String) {
        guard let staged = stagedLogin, !BrowserTabGroupStore.isBlankURL(url) else { return }
        let nextURL = URL(string: url)
        let stagedURL = URL(string: staged.loginURL)
        if nextURL?.host != stagedURL?.host || nextURL?.path != stagedURL?.path {
            scheduleStagedLoginPromotion(delayMilliseconds: 350)
        }
    }

    private func scheduleStagedLoginPromotion(delayMilliseconds: Int) {
        loginPromptTask?.cancel()
        loginPromptTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(delayMilliseconds))
            guard !Task.isCancelled, let self else { return }
            self.promoteStagedLogin()
        }
    }

    private func promoteStagedLogin() {
        loginPromptTask = nil
        guard let capture = stagedLogin else { return }
        stagedLogin = nil
        guard !BrowserCredentialHelper.isNeverSaveHost(capture.host) else { return }
        guard let prompt = SecretVault.shared.pendingBrowserLogin(for: capture, sitesFileURL: sitesFileURL) else {
            return
        }
        presentedLogin = capture
        pendingLoginPrompt = prompt
    }

    private func handleSaveSecret(
        _ req: Companion.BrowserSaveSecretRequest,
        onSecretSaved: (() -> Void)?
    ) async -> HTTPResponse {
        touchActivity()
        guard let capture = presentedLogin, let prompt = pendingLoginPrompt, capture.id == req.captureID else {
            return .error(404, "That login prompt expired. Log in again to save it.")
        }
        let name = req.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let variable = req.variable.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let username = req.username.trimmingCharacters(in: .whitespacesAndNewlines)
        let note = req.note.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return .error(400, "Enter a name for this secret.") }
        guard SecretEntry.isValidVariable(variable) else {
            return .error(400, "Variable names use uppercase letters, digits, and underscores, starting with a letter.")
        }

        let vault = SecretVault.shared
        try? vault.reload()
        if vault.entries.contains(where: { $0.id != req.updateSecretID && $0.variable.caseInsensitiveCompare(variable) == .orderedSame }) {
            return .error(409, "A secret named $\(variable) already exists.")
        }
        var seenProjects: Set<String> = []
        let projects = req.projects.filter { !$0.isEmpty && seenProjects.insert($0).inserted }
        var seenStudios: Set<UUID> = []
        let studios = req.studios.filter { seenStudios.insert($0).inserted }

        var entry: SecretEntry
        if let updateID = req.updateSecretID, let existing = vault.entries.first(where: { $0.id == updateID }) {
            entry = existing
            entry.name = name
            entry.variable = variable
            entry.username = username
            entry.note = note
            entry.projects = projects
            entry.studios = studios
        } else {
            entry = SecretEntry(
                name: name,
                variable: variable,
                note: note,
                username: username,
                projects: projects,
                studios: studios
            )
        }

        do {
            try vault.save(entry, value: capture.password)
        } catch {
            return .error(500, error.localizedDescription)
        }

        if req.saveSite {
            _ = try? BrowserCredentialHelper.upsertSavedSite(
                name: name,
                originURL: prompt.originURL,
                loginURL: prompt.loginURL,
                secretVariable: variable,
                sitesFileURL: sitesFileURL
            )
        }

        clearPendingCredentials()
        onSecretSaved?()
        return .json(Companion.BrowserActionResponse(ok: true, text: "Saved \(name) ($\(variable))", status: await buildStatus()))
    }

    private func handleDismissSecret(_ req: Companion.BrowserDismissSecretRequest) async -> HTTPResponse {
        touchActivity()
        if req.neverForSite, let host = pendingLoginPrompt?.host, !host.isEmpty {
            BrowserCredentialHelper.addNeverSaveHost(host)
        }
        if req.captureID == nil || req.captureID == pendingLoginPrompt?.id {
            clearPendingCredentials()
        }
        return .json(Companion.BrowserActionResponse(ok: true, status: await buildStatus()))
    }

    private func handleAction(_ action: Companion.BrowserActionRequest) async -> HTTPResponse {
        touchActivity()
        switch action.kind {
        case "selectTab":
            guard let id = action.tabID else { return .error(400, "Missing tabID") }
            groupStore.setActiveTab(id)
            // With an address: a link found this tab by its page. A report whose file changed since is loaded again.
            if await ensureConnected(preferredTabID: id), connectedTabID == id, action.url != nil, currentURL.lowercased().hasPrefix("file:"),
               let reply = try? await sendCDP("Runtime.evaluate", params: ["expression": "performance.timeOrigin", "returnByValue": true]),
               let loaded = (reply["result"] as? [String: Any])?["value"] as? Double,
               BrowserLink.fileChanged(currentURL, since: loaded) {
                _ = try? await sendCDP("Page.reload", params: ["ignoreCache": false])
            }
            return .json(Companion.BrowserActionResponse(ok: true, status: await buildStatus()))

        case "newTab":
            let targetURL = normalizedURL(action.url ?? "about:blank")
            let createdID = await createChromeTab(url: targetURL)
            if let createdID {
                let live = BrowserTabGroupStore.LiveTab(id: createdID, title: "", url: targetURL)
                if let gid = action.groupID, !gid.isEmpty {
                    _ = groupStore.assignTab(live, toGroup: gid)
                } else if let sid = action.sessionID, !sid.isEmpty {
                    _ = groupStore.createGroup(name: action.name ?? "Session", color: action.color, sessionID: sid, initialTab: live)
                }
                _ = await ensureConnected(preferredTabID: createdID)
            }
            return .json(Companion.BrowserActionResponse(ok: true, status: await buildStatus()))

        case "closeTab":
            guard let id = action.tabID else { return .error(400, "Missing tabID") }
            let wasSelected = id == selectedTabID
            guard let model = CompanionServer.shared.model else { return .error(503, "Browser is starting.") }
            do { _ = try await BrowserHousekeeping.shared.perform(.init(action: .close, id: id)) { model.sessions } }
            catch { return .error(409, error.localizedDescription) }
            if wasSelected {
                tearDownSocket(clearFrame: true)
                selectedTabID = nil
            }
            try? await Task.sleep(for: .milliseconds(120))
            _ = await ensureConnected()
            return .json(Companion.BrowserActionResponse(ok: true, status: await buildStatus()))

        case "createGroup":
            let rawTabs = await fetchRawTabs() ?? []
            let initial = action.tabID.flatMap { tid in rawTabs.first(where: { $0.id == tid }) }
                .map { BrowserTabGroupStore.LiveTab(id: $0.id, title: $0.title, url: $0.url) }
            _ = groupStore.createGroup(
                name: action.name ?? "Tab Group",
                color: action.color,
                sessionID: action.sessionID,
                initialTab: initial
            )
            return .json(Companion.BrowserActionResponse(ok: true, status: await buildStatus()))

        case "renameGroup":
            guard let gid = action.groupID, let name = action.name else { return .error(400, "Missing groupID or name") }
            _ = groupStore.renameGroup(gid, to: name)
            return .json(Companion.BrowserActionResponse(ok: true, status: await buildStatus()))

        case "setGroupColor":
            guard let gid = action.groupID, let color = action.color else { return .error(400, "Missing groupID or color") }
            _ = groupStore.setColor(color, forGroup: gid)
            return .json(Companion.BrowserActionResponse(ok: true, status: await buildStatus()))

        case "toggleGroupCollapsed":
            guard let gid = action.groupID else { return .error(400, "Missing groupID") }
            let current = groupStore.loadGroups().first(where: { $0.id == gid })?.collapsed ?? false
            _ = groupStore.setCollapsed(action.collapsed ?? !current, forGroup: gid)
            return .json(Companion.BrowserActionResponse(ok: true, status: await buildStatus()))

        case "assignTabToGroup":
            guard let tid = action.tabID else { return .error(400, "Missing tabID") }
            let rawTabs = await fetchRawTabs() ?? []
            let match = rawTabs.first(where: { $0.id == tid })
            let live = BrowserTabGroupStore.LiveTab(id: tid, title: match?.title ?? "", url: match?.url ?? "")
            if let sid = action.sessionID, !sid.isEmpty, action.groupID == nil {
                _ = groupStore.createGroup(name: action.name ?? "Session", color: action.color, sessionID: sid, initialTab: live)
            } else {
                _ = groupStore.assignTab(live, toGroup: action.groupID)
            }
            return .json(Companion.BrowserActionResponse(ok: true, status: await buildStatus()))

        case "linkGroupToSession":
            guard let gid = action.groupID else { return .error(400, "Missing groupID") }
            _ = groupStore.linkGroup(gid, toSession: action.sessionID, sessionTitle: action.name)
            return .json(Companion.BrowserActionResponse(ok: true, status: await buildStatus()))

        case "ungroup":
            guard let gid = action.groupID else { return .error(400, "Missing groupID") }
            _ = groupStore.ungroup(gid)
            return .json(Companion.BrowserActionResponse(ok: true, status: await buildStatus()))

        case "closeGroup":
            guard let gid = action.groupID else { return .error(400, "Missing groupID") }
            guard let model = CompanionServer.shared.model else { return .error(503, "Browser is starting.") }
            let closedSet: Set<String>
            do {
                let before = Set(groupStore.loadGroups().first { $0.id == gid }?.tabIDs ?? [])
                let result = try await BrowserHousekeeping.shared.perform(.init(action: .closeGroup, id: gid)) { model.sessions }
                closedSet = before.subtracting(result.rows.map(\.id))
            } catch { return .error(409, error.localizedDescription) }
            if let sel = selectedTabID, closedSet.contains(sel) {
                tearDownSocket(clearFrame: true)
                selectedTabID = nil
            }
            try? await Task.sleep(for: .milliseconds(120))
            _ = await ensureConnected()
            return .json(Companion.BrowserActionResponse(ok: true, status: await buildStatus()))

        case "restoreGroup":
            guard let gid = action.groupID else { return .error(400, "Missing groupID") }
            if let rawTabs = await fetchRawTabs() {
                _ = await restoreGroupSavedTabs(gid, liveTabs: rawTabs)
            } else {
                try? await runAgentBrowser(arguments: ["open", "about:blank"], chatID: nil)
                if let rawTabs = await fetchRawTabs() {
                    _ = await restoreGroupSavedTabs(gid, liveTabs: rawTabs)
                }
            }
            return .json(Companion.BrowserActionResponse(ok: true, status: await buildStatus()))

        case "navigate":
            guard await ensureConnected(preferredTabID: action.tabID) else { return .error(404, "Agent Browser is stopped.") }
            let target = normalizedURL(action.url ?? "")
            guard !target.isEmpty else { return .error(400, "Empty URL") }
            currentURL = target
            _ = try? await sendCDP("Page.navigate", params: ["url": target])
            try? await Task.sleep(for: .milliseconds(200))
            await refreshNavigationHistory()
            return .json(Companion.BrowserActionResponse(ok: true, status: await buildStatus()))

        case "back", "forward":
            guard await ensureConnected(preferredTabID: action.tabID) else { return .error(404, "Agent Browser is stopped.") }
            await navigateHistory(delta: action.kind == "back" ? -1 : 1)
            return .json(Companion.BrowserActionResponse(ok: true, status: await buildStatus()))

        case "reload":
            guard await ensureConnected(preferredTabID: action.tabID) else { return .error(404, "Agent Browser is stopped.") }
            sendCDPFireAndForget("Page.reload")
            return .json(Companion.BrowserActionResponse(ok: true))

        case "tap":
            guard await ensureConnected(preferredTabID: action.tabID), let (x, y) = await pagePoint(action) else {
                return .error(400, "Missing coordinates")
            }
            await click(x: x, y: y, button: action.button ?? "left", count: max(1, action.clickCount ?? 1), modifiers: action.modifiers ?? 0)
            return .json(Companion.BrowserActionResponse(ok: true))

        case "move":
            guard await ensureConnected(preferredTabID: action.tabID), let (x, y) = await pagePoint(action) else {
                return .error(400, "Missing coordinates")
            }
            let btn = action.button ?? "none"
            let buttons = btn == "left" ? 1 : (btn == "right" ? 2 : 0)
            sendCDPFireAndForget("Input.dispatchMouseEvent", params: [
                "type": "mouseMoved", "x": x, "y": y, "button": btn, "buttons": buttons, "modifiers": action.modifiers ?? 0,
            ])
            return .json(Companion.BrowserActionResponse(ok: true))

        case "mouseDown":
            guard await ensureConnected(preferredTabID: action.tabID), let (x, y) = await pagePoint(action) else {
                return .error(400, "Missing coordinates")
            }
            pressing = true
            let btn = action.button ?? "left"
            let buttons = btn == "right" ? 2 : 1
            let count = max(1, action.clickCount ?? 1)
            let mods = action.modifiers ?? 0
            sendCDPFireAndForget("Input.dispatchMouseEvent", params: ["type": "mouseMoved", "x": x, "y": y, "button": "none", "buttons": 0, "modifiers": mods])
            sendCDPFireAndForget("Input.dispatchMouseEvent", params: [
                "type": "mousePressed", "x": x, "y": y, "button": btn, "buttons": buttons, "clickCount": count, "modifiers": mods,
            ])
            return .json(Companion.BrowserActionResponse(ok: true))

        case "mouseUp":
            guard await ensureConnected(preferredTabID: action.tabID), let (x, y) = await pagePoint(action) else {
                return .error(400, "Missing coordinates")
            }
            pressing = false; pressedAt = Date()
            let btn = action.button ?? "left"
            let count = max(1, action.clickCount ?? 1)
            sendCDPFireAndForget("Input.dispatchMouseEvent", params: [
                "type": "mouseReleased", "x": x, "y": y, "button": btn, "buttons": 0, "clickCount": count, "modifiers": action.modifiers ?? 0,
            ])
            return .json(Companion.BrowserActionResponse(ok: true))

        case "rightClick":
            guard await ensureConnected(preferredTabID: action.tabID), let (x, y) = await pagePoint(action) else {
                return .error(400, "Missing coordinates")
            }
            await click(x: x, y: y, button: "right", count: 1, modifiers: action.modifiers ?? 0)
            return .json(Companion.BrowserActionResponse(ok: true))

        case "scroll":
            guard await ensureConnected(preferredTabID: action.tabID), let (x, y) = await pagePoint(action) else {
                return .error(400, "Missing coordinates")
            }
            sendCDPFireAndForget("Input.dispatchMouseEvent", params: [
                "type": "mouseWheel",
                "x": x,
                "y": y,
                "deltaX": action.deltaX ?? 0,
                "deltaY": action.deltaY ?? 0,
            ])
            return .json(Companion.BrowserActionResponse(ok: true))

        case "insertText":
            guard await ensureConnected(preferredTabID: action.tabID), let text = action.text, !text.isEmpty else {
                return .error(400, "Missing text")
            }
            sendCDPFireAndForget("Input.insertText", params: ["text": text])
            return .json(Companion.BrowserActionResponse(ok: true))

        case "key":
            guard await ensureConnected(preferredTabID: action.tabID), let key = action.key else {
                return .error(400, "Missing key")
            }
            let code = action.code ?? key
            let vk = action.vk ?? 0
            let mods = action.modifiers ?? 0
            var down: [String: Any] = [
                "type": key == "Enter" || action.text == nil ? "rawKeyDown" : "keyDown",
                "key": key, "code": code, "windowsVirtualKeyCode": vk, "nativeVirtualKeyCode": vk, "modifiers": mods,
            ]
            if let t = action.text ?? (key == "Enter" ? "\r" : nil) {
                down["text"] = t
                down["unmodifiedText"] = t
            }
            if let commands = action.commands, !commands.isEmpty {
                down["commands"] = commands
            }
            sendCDPFireAndForget("Input.dispatchKeyEvent", params: down)
            if key == "Enter" && mods == 0 {
                sendCDPFireAndForget("Input.dispatchKeyEvent", params: [
                    "type": "char", "key": "Enter", "code": "Enter", "windowsVirtualKeyCode": 13, "text": "\r", "unmodifiedText": "\r",
                ])
            }
            sendCDPFireAndForget("Input.dispatchKeyEvent", params: [
                "type": "keyUp", "key": key, "code": code, "windowsVirtualKeyCode": vk, "nativeVirtualKeyCode": vk, "modifiers": mods,
            ])
            return .json(Companion.BrowserActionResponse(ok: true))

        case "copy":
            guard await ensureConnected(preferredTabID: action.tabID) else { return .error(404, "Agent Browser is stopped.") }
            var copied = ""
            if let res = try? await sendCDP("Runtime.evaluate", params: ["expression": "window.getSelection()?.toString() || ''", "returnByValue": true]),
               let inner = res["result"] as? [String: Any],
               let str = inner["value"] as? String {
                copied = str
            }
            return .json(Companion.BrowserActionResponse(ok: true, text: copied))

        case "selectAll":
            guard await ensureConnected(preferredTabID: action.tabID) else { return .error(404, "Agent Browser is stopped.") }
            sendCDPFireAndForget("Input.dispatchKeyEvent", params: [
                "type": "keyDown", "key": "a", "code": "KeyA", "windowsVirtualKeyCode": 65, "modifiers": 4, "commands": ["selectAll"],
            ])
            sendCDPFireAndForget("Input.dispatchKeyEvent", params: [
                "type": "keyUp", "key": "a", "code": "KeyA", "windowsVirtualKeyCode": 65, "modifiers": 4,
            ])
            return .json(Companion.BrowserActionResponse(ok: true))

        default:
            return .error(400, "Unknown browser action: \(action.kind)")
        }
    }

    /// Where an action's point is on the page. The phone sends points in the frame it shows; Chrome
    /// takes them in the page's own measure, which differs once it has shrunk the page to fit.
    private func pagePoint(_ action: Companion.BrowserActionRequest) async -> (Double, Double)? {
        guard let x = action.x, let y = action.y else { return nil }
        let start = Date()
        while screenshot != nil {
            // A page too busy to be pictured still gets its taps; the picture is taken again later.
            if Date().timeIntervalSince(start) > 0.4 { repairAfterScreenshot(); break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return (x / pageScale, y / pageScale)
    }

    /// One click, press before release. A mobile site gets a real touch (Chrome makes the click from
    /// it): it was told it's on a touchscreen, and its touch-only buttons ignored a mouse. Double,
    /// right and modified clicks have no touch of their own and stay with the mouse.
    private func click(x: Double, y: Double, button: String, count: Int, modifiers: Int) async {
        guard let socket = wsTask else { return }
        pressing = true
        defer { pressing = false; pressedAt = Date() }
        var touched = false, busy = false
        if Date().timeIntervalSince(foundBusy) < 1 {
            busy = true
        } else if button == "left", count == 1, modifiers == 0, appliedModeByTab[connectedTabID ?? ""] == true {
            let finger: [String: Any] = ["x": x, "y": y, "radiusX": 12, "radiusY": 12, "force": 1, "id": 1]
            touched = (try? await sendCDP("Input.dispatchTouchEvent", params: ["type": "touchStart", "touchPoints": [finger]], atMost: .milliseconds(300))) != nil
            guard wsTask === socket else { return }
            // Chrome drops a touch on a page too busy to take it. A mouse click waits its turn.
            if !touched {
                busy = true
                foundBusy = Date()
                sendCDPFireAndForget("Input.dispatchTouchEvent", params: ["type": "touchCancel", "touchPoints": [[String: Any]]()])
            }
        }
        if !touched {
            let mouse: [String: Any] = ["x": x, "y": y, "modifiers": modifiers]
            sendCDPFireAndForget("Input.dispatchMouseEvent", params: mouse.merging(["type": "mouseMoved", "button": "none", "buttons": 0]) { $1 })
            let press = mouse.merging([
                "type": "mousePressed", "button": button, "buttons": button == "right" ? 2 : 1, "clickCount": count,
            ]) { $1 }
            if busy { sendCDPFireAndForget("Input.dispatchMouseEvent", params: press) }
            else { _ = try? await sendCDP("Input.dispatchMouseEvent", params: press, atMost: .milliseconds(300)) }
        }
        try? await Task.sleep(for: .milliseconds(25))
        // Another tab by now: its page has no press to release.
        guard wsTask === socket else { return }
        // Not waited for: the page answers once its click handlers finish, however slow they are.
        if touched {
            sendCDPFireAndForget("Input.dispatchTouchEvent", params: ["type": "touchEnd", "touchPoints": [[String: Any]]()])
        } else {
            sendCDPFireAndForget("Input.dispatchMouseEvent", params: [
                "type": "mouseReleased", "x": x, "y": y, "button": button, "buttons": 0, "clickCount": count, "modifiers": modifiers,
            ])
        }
    }

    private func normalizedURL(_ rawInput: String) -> String {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if trimmed.contains("://") || trimmed.hasPrefix("about:") || trimmed.hasPrefix("data:") { return trimmed }
        if !trimmed.contains(" ") && (trimmed.contains(".") || trimmed.hasPrefix("localhost")) {
            return trimmed.hasPrefix("localhost") ? "http://\(trimmed)" : "https://\(trimmed)"
        }
        let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? trimmed
        return "https://www.google.com/search?q=\(encoded)"
    }

    private func refreshNavigationHistory() async {
        guard let result = try? await sendCDP("Page.getNavigationHistory"),
              let idx = result["currentIndex"] as? Int,
              let entries = result["entries"] as? [[String: Any]] else { return }
        canGoBack = idx > 0
        canGoForward = idx + 1 < entries.count
        if idx >= 0, idx < entries.count {
            if let url = entries[idx]["url"] as? String { currentURL = url }
            if let title = entries[idx]["title"] as? String, !title.isEmpty { currentTitle = title }
        }
    }

    private func navigateHistory(delta: Int) async {
        guard let result = try? await sendCDP("Page.getNavigationHistory"),
              let idx = result["currentIndex"] as? Int,
              let entries = result["entries"] as? [[String: Any]] else { return }
        let targetIdx = idx + delta
        guard targetIdx >= 0, targetIdx < entries.count,
              let entryID = entries[targetIdx]["id"] as? Int else { return }
        _ = try? await sendCDP("Page.navigateToHistoryEntry", params: ["entryId": entryID])
        await refreshNavigationHistory()
    }

    @discardableResult
    private func sendCDP(_ method: String, params: [String: Any] = [:], atMost limit: Duration? = nil) async throws -> [String: Any] {
        guard let task = wsTask else {
            throw NSError(domain: "DaemonBrowserBridge", code: -2, userInfo: [NSLocalizedDescriptionKey: "Not connected to browser tab."])
        }
        let id = nextMessageID
        nextMessageID += 1
        let payload: [String: Any] = ["id": id, "method": method, "params": params]
        let data = try JSONSerialization.data(withJSONObject: payload)
        let text = String(decoding: data, as: UTF8.self)
        return try await withCheckedThrowingContinuation { cont in
            pendingCalls[id] = cont
            if let limit {
                Task { [weak self] in
                    try? await Task.sleep(for: limit)
                    self?.pendingCalls.removeValue(forKey: id)?.resume(throwing: CancellationError())
                }
            }
            task.send(.string(text)) { [weak self] err in
                if let err {
                    Task { @MainActor in
                        if let pending = self?.pendingCalls.removeValue(forKey: id) {
                            pending.resume(throwing: err)
                        }
                    }
                }
            }
        }
    }

    private func sendCDPFireAndForget(_ method: String, params: [String: Any] = [:]) {
        guard let task = wsTask else { return }
        let id = nextMessageID
        nextMessageID += 1
        let payload: [String: Any] = ["id": id, "method": method, "params": params]
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return }
        let text = String(decoding: data, as: UTF8.self)
        task.send(.string(text)) { _ in }
    }

    private static func bundledScriptURL() -> URL? {
        let fm = FileManager.default
        if let exe = Bundle.main.executableURL {
            let sibling = exe.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Resources/bin/agent-browser")
            if fm.isExecutableFile(atPath: sibling.path) { return sibling }
        }
        if let res = Bundle.main.resourceURL?.appendingPathComponent("bin/agent-browser"), fm.isExecutableFile(atPath: res.path) {
            return res
        }
        let appRes = URL(fileURLWithPath: "/Applications/\(Flavor.current.appName).app/Contents/Resources/bin/agent-browser")
        if fm.isExecutableFile(atPath: appRes.path) { return appRes }
        let homeBin = fm.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/agent-browser")
        if fm.isExecutableFile(atPath: homeBin.path) { return homeBin }
        let cwdBin = URL(fileURLWithPath: fm.currentDirectoryPath).appendingPathComponent("bin/agent-browser")
        if fm.isExecutableFile(atPath: cwdBin.path) { return cwdBin }
        return nil
    }

    private func runAgentBrowser(arguments: [String], chatID: String? = nil) async throws {
        guard let script = Self.bundledScriptURL() else {
            throw NSError(domain: "DaemonBrowserBridge", code: -1, userInfo: [NSLocalizedDescriptionKey: "Couldn't find bundled agent-browser script."])
        }
        let dataDir = Flavor.current.dataDirectory.path
        try await Task.detached(priority: .userInitiated) {
            let proc = Process()
            proc.executableURL = script
            proc.arguments = arguments
            var env = ProcessInfo.processInfo.environment
            if env["CHATTERBOX_DATA_DIR"] == nil { env["CHATTERBOX_DATA_DIR"] = dataDir }
            if let chatID, !chatID.isEmpty { env["CHATTERBOX_CHAT_ID"] = chatID }
            env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + (env["PATH"] ?? "/usr/bin:/bin")
            proc.environment = env
            let errPipe = Pipe()
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = errPipe
            try proc.run()
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            if proc.terminationStatus != 0 {
                let errText = String(data: errData, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? "Exit code \(proc.terminationStatus)"
                throw NSError(domain: "DaemonBrowserBridge", code: Int(proc.terminationStatus), userInfo: [NSLocalizedDescriptionKey: errText])
            }
        }.value
    }
}

/// The Mac UI, its paired service and the Studio workspace job exchange one
/// small file. Serialize the read/merge/replace step across processes.
@MainActor
enum MacModelColors {
    private struct FileStamp: Equatable {
        let path: String
        let inode: UInt64
        let mtimeSec: Int
        let mtimeNsec: Int
        let size: Int64

        static func of(_ url: URL) -> FileStamp? {
            var st = stat()
            guard stat(url.path, &st) == 0 else { return nil }
            return FileStamp(path: url.path, inode: st.st_ino, mtimeSec: st.st_mtimespec.tv_sec,
                             mtimeNsec: st.st_mtimespec.tv_nsec, size: st.st_size)
        }
    }

    private static var pending = Companion.ModelColors()
    private static var cached: (stamp: FileStamp, value: Companion.ModelColors)?

    static func update(merging incoming: Companion.ModelColors = .init(),
                       edits: [String:String] = [:]) -> Companion.ModelColors? {
        let root = RuntimePaths.data
        let file = root.appendingPathComponent("ModelColors.json")
        if incoming == .init(), edits.isEmpty, pending == .init(),
           let stamp = FileStamp.of(file),
           let hit = cached, hit.stamp == stamp {
            return hit.value
        }
        pending.edit(edits)

        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let fd = open(root.appendingPathComponent("ModelColors.lock").path, O_RDWR | O_CREAT | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { return nil }
            defer { close(fd) }
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { return nil }
            let existing: Companion.ModelColors?
            if FileManager.default.fileExists(atPath: file.path) {
                let decoded = try JSONDecoder().decode(Companion.ModelColors.self, from: Data(contentsOf: file))
                guard decoded.isValid else { return nil }
                existing = decoded
            } else { existing = nil }
            let initial = existing ?? .initial(CompanionMapper.iconDefaults, desktop: true)
            var palette = initial.merging(incoming).merging(pending)
            // An explicit local pick also wins if the previous pick had
            // the same millisecond timestamp.
            if !edits.isEmpty { palette.edit(edits) }
            if palette != existing {
                try JSONEncoder().encode(palette).write(to: file, options: .atomic)
            }
            pending = .init()
            cached = FileStamp.of(file).map { ($0, palette) }
            return palette
        } catch { return nil }
    }
}
