#if os(macOS) && !CHATTERBOX_HEADLESS
import Foundation
import Darwin

// A projection, never a local ChatSession. In particular, ignore the remote draft,
// provider state and local paths. Both editions use the MacBook’s existing SSH trust.
struct StudioThread: Decodable, Identifiable, Equatable {
    struct Record: Decodable, Equatable {
        let id: UUID
        let title: String?
        let activeBackend: String?
        let updatedAt: Date
        let archivedAt: Date?
        let assistantID: UUID?
        var hubID: UUID? = nil
        var projectFolder: String? = nil
        var studioWorkingFolder: String? = nil
        var chatCategoryID: UUID? = nil
        var tags: [String]? = nil
        var sidechatOf: UUID? = nil
        var workOf: UUID? = nil
        let items: [Message]
    }
    struct Message: Decodable, Identifiable, Equatable {
        let id: UUID
        let kind: String
        let text: String
        let phase: String?
        let timestamp: Date?
        var detail: String? = nil
    }
    struct Summary: Decodable, Equatable {
        let action: String?
        let preview: String?
    }
    let record: Record
    let running: Bool
    let revision: Int
    let summary: Summary?
    let totalCount: Int?
    let pendingItems: [Message]?
    var place: ThreadPlace? = nil
    var id: UUID { record.id }
    var title: String {
        if let title = record.title, !title.isEmpty { return title }
        return "New chat"
    }
    var backend: String { record.activeBackend ?? "claude" }
    var waiting: Bool { !(pendingItems ?? []).isEmpty }
    var available: Bool { record.archivedAt == nil && !running && !waiting }
}

/// Read-only projection of the same Hub, Space and tool settings used by the Studio.
/// It contains no account tokens, commands, or thread history.
struct StudioCatalog: Decodable, Equatable, Sendable {
    struct Folder: Decodable, Equatable, Identifiable, Sendable {
        let name: String
        let folder: String
        var id: String { folder }
        let icon: String?
        let role: String?
        let context: String?
        let skills: [String]?
        let tools: [String]?
        let unavailable: [String]?
        let playbooks: [String]?
    }
    struct Hub: Decodable, Equatable, Identifiable, Sendable {
        let id: UUID
        let root: Folder
        let spaces: [Folder]
        let playbook: String?
        private enum Keys: CodingKey { case id, spaces, playbook }
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: Keys.self)
            id = try container.decode(UUID.self, forKey: .id)
            root = try Folder(from: decoder)
            spaces = try container.decode([Folder].self, forKey: .spaces)
            playbook = try container.decodeIfPresent(String.self, forKey: .playbook)
        }
    }
    struct Category: Decodable, Equatable, Identifiable, Sendable {
        let id: UUID
        let name: String
        let sortOrder: Int
    }
    let version: Int
    let hubs: [Hub]
    let nested: [Folder]
    let playbooks: [Folder]
    let categories: [Category]
    let tools: [String]
    let unavailable: [String]
    let skills: [String]

    var folders: [Folder] {
        var seen = Set<String>()
        let all = hubs.map(\.root) + hubs.flatMap(\.spaces) + nested + playbooks
        return all.filter { seen.insert($0.folder).inserted }
    }
    func parent(of path: String) -> Folder? {
        folders.filter { path.hasPrefix($0.folder + "/") }.max { $0.folder.count < $1.folder.count }
    }

    func children(of folder: Folder) -> [Folder] {
        if let hub = hubs.first(where: { $0.root.folder == folder.folder && $0.playbook != nil }) {
            return hub.spaces
        }
        let declared = hubs.first { $0.root.folder == folder.folder }?.spaces ?? []
        let descendants = nested.filter { $0.folder.hasPrefix(folder.folder + "/") }
        let parents = Set((declared + descendants).map(\.folder))
        let direct = descendants.filter { child in
            var p = (child.folder as NSString).deletingLastPathComponent
            while p.count > folder.folder.count {
                if parents.contains(p) { return false }
                p = (p as NSString).deletingLastPathComponent
            }
            return true
        }
        return declared + direct.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func threads(in folder: Folder, all: [StudioThread]) -> [StudioThread] {
        let hub = hubs.first { $0.root.folder == folder.folder }
        let spaces = hub.flatMap { $0.playbook == nil ? nil : $0.spaces.map(\.folder) } ?? [folder.folder]
        var ids = Set(all.compactMap { thread -> UUID? in
            let r = thread.record
            if let hub, r.hubID == hub.id { return thread.id }
            guard let path = r.studioWorkingFolder ?? r.projectFolder,
                  spaces.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) else { return nil }
            return thread.id
        })
        // Include a sidechat or work thread whose own folder is separate from its parent.
        let agentIDs = Set(all.filter { $0.record.assistantID != nil }.map(\.id))
        var previous = 0
        while previous < ids.count {
            previous = ids.count
            for row in all {
                if let owner = row.record.workOf, agentIDs.contains(owner) { continue }
                if let parent = row.record.sidechatOf ?? row.record.workOf, ids.contains(parent) { ids.insert(row.id) }
            }
        }
        return all.filter { ids.contains($0.id) }
    }
}

struct StudioReading: Decodable, Equatable {
    let level: String
    let cpuPercent: Int?
    let memoryPercent: Int?
}

struct StudioSnapshot {
    let threads: [StudioThread]
    let detail: StudioThread?
    let pressure: StudioReading?
    var catalog: StudioCatalog? = nil
    /// The other Mac's version (AppVersion.text; "0": from before versions).
    var version: String? = nil
}

enum StudioLinkError: LocalizedError {
    case disconnected, incompatible, wrongHost, unavailable, rejected, uncertain, remote(String)
    var errorDescription: String? {
        switch self {
        case .disconnected: "Can’t reach \(Flavor.otherComputer). Check that it’s awake and online."
        case .incompatible: "Update \(Flavor.studioHost.appName) on \(Flavor.otherComputer) to reconnect."
        case .wrongHost: "Couldn’t verify \(Flavor.otherComputer)’s identity or its \(Flavor.studioHost.appName) service."
        case .unavailable: "This thread is busy, waiting for input, or no longer available."
        case .rejected: "\(Flavor.otherComputer) declined this request. Check the thread before trying again."
        case .uncertain: "Delivery is uncertain. Check this conversation before sending again."
        case .remote(let message): message
        }
    }
}

/// Send only the user's choices. The Studio applies its own defaults and
/// resolves the folder against its own workspace before inserting a record.
struct StudioCreation: Sendable, Equatable {
    var title: String
    var backend: String?
    var studio: UUID?
    var category: UUID?
    var hub: UUID?
    var space: String?

    var body: [String: Any] {
        var values: [String: Any] = ["title": title]
        values["backend"] = backend
        values["studio"] = studio?.uuidString
        values["category"] = category?.uuidString
        values["hub"] = hub?.uuidString
        values["space"] = space
        return values
    }
}

protocol StudioTransport: Sendable {
    func create(_ request: StudioCreation, operation: UUID) async throws -> StudioThread
    func snapshot(selected: UUID?, knownRevision: Int?, limit: Int) async throws -> StudioSnapshot
    func send(_ text: String, to id: UUID, operation: UUID) async throws
    func agents(_ body: JSON, timeout: Duration) async throws -> JSON
    /// The other Mac's doodles (ReportLibrary.answer): its list, a piece of a page, a pin or removal.
    func doodles(_ body: JSON) async throws -> JSON
    func close() async
}

extension StudioTransport {
    func agents(_ body: JSON, timeout: Duration) async throws -> JSON {
        throw StudioLinkError.incompatible
    }
    func doodles(_ body: JSON) async throws -> JSON {
        throw StudioLinkError.incompatible
    }
}

/// One fixed, encrypted connection per visit. Only this type can issue RPCs.
/// No user input is ever part of the SSH command. The peer uses the same unprivileged
/// role as the Desk CLI, never the Mac UI role. No port forwards or local fallback.
/// Blocking `Darwin.poll`/`read` I/O runs on a dedicated serial queue rather than Swift's
/// cooperative thread pool so slow or offline links can never starve async tasks.
final class StudioLink: StudioTransport, @unchecked Sendable {
    private let queue = DispatchQueue(label: "chatterbox.studio-link", qos: .userInitiated)
    private var process: Process?
    private var channel: FileHandle?
    private var buffer = Data()
    private var closed = false
    private var catalog: StudioCatalog?
    private var version: String?
    private var connectedAt: Date = .distantPast
    private let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    private struct Hello: Decodable { let version: Int; let role: String; let navigationSummaries: Bool?; let computer: String?; let appVersion: String? }
    private struct Health: Decodable { let state: String }
    private struct Receipt: Decodable { let ok: Bool }
    private struct Response<T: Decodable>: Decodable {
        let id: String
        let error: String?
        let result: T?
    }
    private func disconnect() {
        try? channel?.close()
        channel = nil
        buffer.removeAll()
        if let process, process.isRunning { process.terminate() }
        process = nil
    }
    func close() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { [weak self] in
                self?.closed = true
                self?.disconnect()
                continuation.resume()
            }
        }
    }

    private func connect() throws {
        guard !closed, Flavor.studioConfigured else { throw StudioLinkError.wrongHost }
        if channel != nil && (Flavor.onStudio || process?.isRunning == true) { return }
        disconnect()
        if Flavor.onStudio {
            let flavor = Flavor.current
            guard let fd = UnixSocket.connect(to: flavor.returnSocket) else { throw StudioLinkError.disconnected }
            let client = FileHandle(fileDescriptor:fd, closeOnDealloc:true)
            guard RuntimePeerIdentity.trustedUI(fd, root:flavor.dataDirectory, allowDaemon:true) else {
                try? client.close()
                throw StudioLinkError.wrongHost
            }
            channel = client
            connectedAt = Date()
            let hello: Hello = try call("hello", ["role":"agent"])
            guard hello.version == 1, hello.role == "agent", hello.computer == "MacBook",
                  hello.navigationSummaries == true else { throw StudioLinkError.wrongHost }
            version = hello.appVersion ?? "0"
            let health: Health = try call("health")
            guard health.state == "ready" else { throw StudioLinkError.disconnected }
            return
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        let host = Flavor.studioHost
        let command = """
        test "$(id -un)" = sk-mac-studio &&
        test "$(/usr/sbin/scutil --get LocalHostName)" = Shelbys-Mac-Studio &&
        /bin/launchctl print "gui/$(id -u)/\(host.serviceLabel)" | /usr/bin/grep -q '\(host.studioServiceMarker) => 1' &&
        test -S "$HOME/Library/Application Support/\(host.appName)/daemon.sock" ||
        { printf 'wrong-dev-host\\n'; exit 1; }
        catalog="$HOME/\(host.appName)/Shared Reference/Workspace.json"
        if test -f "$catalog" && test ! -L "$catalog"; then
            /usr/bin/base64 < "$catalog" | /usr/bin/tr -d '\\n'
        fi
        printf '\\n'
        exec /usr/bin/nc -U "$HOME/Library/Application Support/\(host.appName)/daemon.sock"
        """
        p.arguments = Flavor.studioSSHArguments(command)
        p.environment = ["HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        var fds: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { throw StudioLinkError.disconnected }
        let client = FileHandle(fileDescriptor: fds[0], closeOnDealloc: true)
        let child = FileHandle(fileDescriptor: fds[1], closeOnDealloc: true)
        _ = fcntl(fds[0], F_SETNOSIGPIPE, 1)
        _ = fcntl(fds[0], F_SETFD, FD_CLOEXEC)
        p.standardInput = child
        p.standardOutput = child
        p.standardError = FileHandle.nullDevice
        do { try p.run() }
        catch { try? child.close(); throw StudioLinkError.disconnected }
        try child.close()
        process = p
        channel = client
        // A single bounded line before the RPC stream. Older pilots send an empty line.
        let line = try readReply(client.fileDescriptor)
        catalog = Data(base64Encoded: line).flatMap { try? decoder.decode(StudioCatalog.self, from: $0) }
        if catalog?.version != 1 { catalog = nil }
        connectedAt = Date()
        if let hello: Hello = try? call("hello", ["role":"agents-ui"]),
           hello.role == "agents-ui", hello.version == 1, hello.navigationSummaries == true {
            version = hello.appVersion ?? "0"
            // Authenticated MacBook StudioLink peer with scoped Desk management permission.
        } else {
            let hello: Hello = try call("hello", ["role":"agent"])
            guard hello.role == "agent", hello.version == 1, hello.navigationSummaries == true else {
                throw StudioLinkError.incompatible
            }
            version = hello.appVersion ?? "0"
        }
        let health: Health = try call("health")
        guard health.state == "ready" else { throw StudioLinkError.disconnected }
    }

    private func readReply(_ fd: Int32, timeoutSeconds: TimeInterval = 10) throws -> Data {
        let deadline = ProcessInfo.processInfo.systemUptime + timeoutSeconds
        var bytes = [UInt8](repeating: 0, count: 65536)
        var offset = buffer.startIndex
        while true {
            if let newline = buffer[offset...].firstIndex(of: 10) {
                let data = Data(buffer[..<newline])
                buffer.removeSubrange(...newline)
                if data == Data("wrong-dev-host".utf8) { throw StudioLinkError.wrongHost }
                return data
            }
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0, buffer.count < 32 * 1024 * 1024 else { throw StudioLinkError.disconnected }
            var event = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let result = poll(&event, 1, Int32(remaining * 1000))
            if result < 0 && errno == EINTR { continue }
            guard result > 0 else { throw StudioLinkError.disconnected }
            let count = Darwin.read(fd, &bytes, bytes.count)
            guard count > 0 else { throw StudioLinkError.disconnected }
            offset = buffer.endIndex
            buffer.append(contentsOf: bytes.prefix(count))
        }
    }

    private func call<T: Decodable>(_ operation: String, _ body: [String:Any] = [:], id: UUID = UUID()) throws -> T {
        guard let result: T = try optionalCall(operation, body, id: id) else { throw StudioLinkError.incompatible }
        return result
    }

    private func optionalCall<T: Decodable>(_ operation: String, _ body: [String:Any], id: UUID) throws -> T? {
        guard let channel else { throw StudioLinkError.disconnected }
        let object: [String:Any] = ["version":1, "id":id.uuidString, "operation":operation, "body":body]
        var data = try JSONSerialization.data(withJSONObject: object)
        data.append(10)
        try channel.write(contentsOf: data)
        let response = try decoder.decode(Response<T>.self, from: readReply(channel.fileDescriptor))
        guard response.id == id.uuidString else { throw StudioLinkError.incompatible }
        guard response.error == nil else { throw StudioLinkError.rejected }
        return response.result
    }

    func snapshot(selected: UUID?, knownRevision: Int?, limit: Int) async throws -> StudioSnapshot {
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { continuation in
            queue.async { [weak self] in
                guard let self else { continuation.resume(throwing: StudioLinkError.disconnected); return }
                do {
                    // Re-read the verified catalog on the sync cadence, between RPCs.
                    if !Flavor.onStudio && Date().timeIntervalSince(self.connectedAt) >= 300 { self.disconnect() }
                    try self.connect()
                    let all: [StudioThread] = try self.call("list", ["summaryOnly":true, "places":true])
                    let threads = all.filter { $0.record.archivedAt == nil }.sorted { $0.record.updatedAt > $1.record.updatedAt }
                    let pressure: StudioReading? = Flavor.onStudio ? nil : try self.optionalCall("pressure", [:], id: UUID())
                    var detail: StudioThread?
                    if let selected, let row = threads.first(where: { $0.id == selected }), row.revision != knownRevision {
                        detail = try self.call("get", ["chatID":selected.uuidString, "limit":min(500,max(40,limit))])
                        guard detail?.id == selected else { throw StudioLinkError.incompatible }
                    }
                    continuation.resume(returning: StudioSnapshot(threads: threads, detail: detail, pressure: pressure, catalog: self.catalog, version: self.version))
                } catch {
                    self.disconnect()
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func create(_ request: StudioCreation, operation: UUID) async throws -> StudioThread {
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { continuation in
            queue.async { [weak self] in
                guard let self else { continuation.resume(throwing: StudioLinkError.disconnected); return }
                do {
                    try self.connect()
                } catch {
                    continuation.resume(throwing: error)
                    return
                }
                do {
                    let row: StudioThread = try self.call("studio.newChat", request.body, id: operation)
                    continuation.resume(returning: row)
                } catch {
                    self.disconnect()
                    if case StudioLinkError.rejected = error {
                        continuation.resume(throwing: StudioLinkError.rejected)
                    } else {
                        continuation.resume(throwing: StudioLinkError.uncertain)
                    }
                }
            }
        }
    }

    func send(_ text: String, to id: UUID, operation: UUID) async throws {
        let input = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty, !input.hasPrefix("!"), input.utf8.count <= 16000 else { throw StudioLinkError.rejected }
        try Task.checkCancellation()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async { [weak self] in
                guard let self else { continuation.resume(throwing: StudioLinkError.disconnected); return }
                var attempted = false
                do {
                    try self.connect()
                    let row: StudioThread = try self.call("get", ["chatID":id.uuidString, "summaryOnly":true])
                    guard row.id == id, row.available else { throw StudioLinkError.unavailable }
                    attempted = true
                    // The running Studio persists a receipt keyed by this ID. Never replay on reconnect.
                    let receipt: Receipt = try self.call("send", ["chatID":id.uuidString, "text":input], id: operation)
                    guard receipt.ok else { throw StudioLinkError.uncertain }
                    continuation.resume()
                } catch {
                    self.disconnect()
                    if attempted { continuation.resume(throwing: StudioLinkError.uncertain) }
                    else { continuation.resume(throwing: error) }
                }
            }
        }
    }

    func agents(_ body: JSON, timeout: Duration) async throws -> JSON {
        try await request("agents", body, timeout: timeout)
    }

    func doodles(_ body: JSON) async throws -> JSON {
        try await request("doodles", body, timeout: .seconds(20))
    }

    private func request(_ operation: String, _ body: JSON, timeout: Duration) async throws -> JSON {
        try Task.checkCancellation()
        let comps = timeout.components
        let timeoutSeconds = max(5, TimeInterval(comps.seconds) + TimeInterval(comps.attoseconds) / 1e18)
        return try await withCheckedThrowingContinuation { continuation in
            queue.async { [weak self] in
                guard let self else { continuation.resume(throwing: StudioLinkError.disconnected); return }
                do {
                    try self.connect()
                    guard let channel = self.channel else { throw StudioLinkError.disconnected }
                    let id = UUID().uuidString
                    let req = JSON.object([
                        "version": .number(1),
                        "id": .string(id),
                        "operation": .string(operation),
                        "body": body
                    ])
                    var data = try req.encoded()
                    data.append(10)
                    try channel.write(contentsOf: data)
                    let line = try self.readReply(channel.fileDescriptor, timeoutSeconds: timeoutSeconds)
                    let reply = try JSONDecoder().decode(Response<JSON>.self, from: line)
                    guard reply.id == id else { throw StudioLinkError.incompatible }
                    if let err = reply.error {
                        continuation.resume(throwing: StudioLinkError.remote(err))
                        return
                    }
                    continuation.resume(returning: reply.result ?? .null)
                } catch {
                    self.disconnect()
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}
#endif
