#if CHATTERBOX_DEV && !CHATTERBOX_HEADLESS
import Foundation
import Darwin

// A projection, never a local ChatSession. In particular, ignore the remote draft,
// provider state and local paths. The Dev pilot uses the MacBook's existing SSH trust.
struct StudioThread: Decodable, Identifiable, Equatable {
    struct Record: Decodable, Equatable {
        let id: UUID
        let title: String?
        let activeBackend: String?
        let updatedAt: Date
        let archivedAt: Date?
        let assistantID: UUID?
        let items: [Message]
    }
    struct Message: Decodable, Identifiable, Equatable {
        let id: UUID
        let kind: String
        let text: String
        let phase: String?
        let timestamp: Date?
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
    var id: UUID { record.id }
    var title: String {
        if let title = record.title, !title.isEmpty { return title }
        return "New chat"
    }
    var backend: String { record.activeBackend ?? "claude" }
    var waiting: Bool { !(pendingItems ?? []).isEmpty }
    var available: Bool { record.archivedAt == nil && !running && !waiting }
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
}

enum StudioLinkError: LocalizedError {
    case disconnected, incompatible, wrongHost, unavailable, rejected, uncertain
    var errorDescription: String? {
        switch self {
        case .disconnected: "Can’t reach Mac Studio. Check its network connection and Remote Login."
        case .incompatible: "Update Chatterbox Dev on Mac Studio to reconnect."
        case .wrongHost: "Couldn’t verify the Studio’s identity or its Dev service."
        case .unavailable: "This thread is busy, waiting for input, or no longer available."
        case .rejected: "The Studio declined this request. Check the thread before trying again."
        case .uncertain: "Delivery is uncertain. Check this conversation before sending again."
        }
    }
}

protocol StudioTransport: Sendable {
    func snapshot(selected: UUID?, knownRevision: Int?, limit: Int) async throws -> StudioSnapshot
    func send(_ text: String, to id: UUID, operation: UUID) async throws
    func close() async
}

/// One fixed, encrypted connection per visit. Only this type can issue RPCs.
/// No user input is ever part of the SSH command. The peer uses the same unprivileged
/// role as the Desk CLI, never the Mac UI role. No port forwards or local fallback.
actor StudioLink: StudioTransport {
    private var process: Process?
    private var channel: FileHandle?
    private var buffer = Data()
    private var closed = false
    private let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    private struct Hello: Decodable { let version: Int; let role: String; let navigationSummaries: Bool? }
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
    func close() { closed = true; disconnect() }

    private func connect() throws {
        guard !closed, Flavor.current.isDev else { throw StudioLinkError.wrongHost }
        if process?.isRunning == true, channel != nil { return }
        disconnect()
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        let destination = Flavor.current.studioDestination
        let command = """
        test "$(id -un)" = sk-mac-studio &&
        test "$(/usr/sbin/scutil --get LocalHostName)" = Shelbys-Mac-Studio &&
        /bin/launchctl print "gui/$(id -u)/\(Flavor.current.serviceLabel)" | /usr/bin/grep -q 'CHATTERBOX_DEV_PILOT => 1' &&
        test -S "$HOME/Library/Application Support/\(Flavor.current.appName)/daemon.sock" ||
        { printf 'wrong-dev-host\\n'; exit 1; }
        exec /usr/bin/nc -U "$HOME/Library/Application Support/\(Flavor.current.appName)/daemon.sock"
        """
        p.arguments = ["-T", "-S", "none", "-oBatchMode=yes", "-oStrictHostKeyChecking=yes",
                       "-oForwardAgent=no", "-oClearAllForwardings=yes", "-oConnectTimeout=5",
                       "-oServerAliveInterval=10", "-oServerAliveCountMax=2", destination, command]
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
        let hello: Hello = try call("hello", ["role":"agent"])
        guard hello.role == "agent", hello.version == 1, hello.navigationSummaries == true else {
            throw StudioLinkError.incompatible
        }
        let health: Health = try call("health")
        guard health.state == "ready" else { throw StudioLinkError.disconnected }
    }

    private func readReply(_ fd: Int32) throws -> Data {
        let deadline = ProcessInfo.processInfo.systemUptime + 10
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

    func snapshot(selected: UUID?, knownRevision: Int?, limit: Int) throws -> StudioSnapshot {
        do {
            try Task.checkCancellation()
            try connect()
            let all: [StudioThread] = try call("list", ["summaryOnly":true])
            let threads = all.filter { $0.record.archivedAt == nil }.sorted { $0.record.updatedAt > $1.record.updatedAt }
            let pressure: StudioReading? = try optionalCall("pressure", [:], id: UUID())
            var detail: StudioThread?
            if let selected, let row = threads.first(where: { $0.id == selected }), row.revision != knownRevision {
                try Task.checkCancellation()
                detail = try call("get", ["chatID":selected.uuidString, "limit":min(500,max(40,limit))])
                guard detail?.id == selected else { throw StudioLinkError.incompatible }
            }
            return StudioSnapshot(threads: threads, detail: detail, pressure: pressure)
        } catch { disconnect(); throw error }
    }

    func send(_ text: String, to id: UUID, operation: UUID) throws {
        let input = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty, !input.hasPrefix("!"), input.utf8.count <= 16000 else { throw StudioLinkError.rejected }
        var attempted = false
        do {
            try Task.checkCancellation()
            try connect()
            let row: StudioThread = try call("get", ["chatID":id.uuidString, "summaryOnly":true])
            guard row.id == id, row.available else { throw StudioLinkError.unavailable }
            try Task.checkCancellation()
            attempted = true
            // The running Studio persists a receipt keyed by this ID. Never replay on reconnect.
            let receipt: Receipt = try call("send", ["chatID":id.uuidString, "text":input], id: operation)
            guard receipt.ok else { throw StudioLinkError.uncertain }
        } catch {
            disconnect()
            if attempted { throw StudioLinkError.uncertain }
            throw error
        }
    }
}
#endif
