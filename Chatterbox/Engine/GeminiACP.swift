import Foundation
import Observation

struct GeminiError: LocalizedError {
    var message: String
    var errorDescription: String? { message }
}

/// One `agy acp` process (Google's Antigravity CLI over the Agent Client Protocol), owned by
/// one chat. Like Claude Code's, it runs in ChatterboxHost so a reply outlives the app, and
/// `offset` is how far its output has been read. It speaks JSON-RPC 2.0 over stdio: requests
/// we send (`session/prompt`, …) get replies; agy sends `session/update` notifications and
/// asks us things (`session/request_permission`). See plans/gemini-agent.md for the protocol.
@MainActor
final class GeminiACPProcess {
    /// Notifications and agy's own requests (which carry an `id` to answer with `respond`).
    var onMessage: ((JSON) -> Void)?
    /// Called once if the process ends; the text is the last thing it printed to stderr.
    var onExit: ((_ status: Int32, _ detail: String) -> Void)?

    private(set) var hostID: String?
    private(set) var offset = 0
    private var running = false
    private var nextID = 1
    /// Ids differ per attach, so a reply to a request from before a relaunch never matches a new one.
    private let idPrefix = "c" + UUID().uuidString.prefix(6) + "-"
    private var pending: [String: CheckedContinuation<JSON, Error>] = [:]

    var isRunning: Bool { running }
    var canReleaseIdleProcess: Bool { pending.isEmpty }

    nonisolated static func locateBinary() -> String? { BinaryLocator.find("agy", customPathKey: "agyPath") }

    /// Starts `agy acp` in the host under `id`. Extra `addDirs` are passed as `--add-dir`
    /// so Gemini discovers scoped skills staged for this session.
    func start(cwd: String, environment: [String: String], id: String, addDirs: [String] = []) throws {
        guard let binary = Self.locateBinary() else {
            throw GeminiError(message: "Couldn't find the `agy` command (Antigravity CLI). Install it from antigravity.google/cli, or set its path in Settings.")
        }
        let arguments = ["acp"] + addDirs.flatMap { ["--add-dir", $0] }
        try HostClient.shared.spawn(id: id, executable: binary, arguments: arguments, cwd: cwd,
                                    environment: BinaryLocator.environment.merging(environment) { $1 }, kind: "gemini")
        try attach(id: id, from: 0)
    }

    /// Follows a process already in the host, replaying its output from `offset` first.
    func attach(id: String, from offset: Int) throws {
        hostID = id
        self.offset = offset
        running = true
        try HostClient.shared.attach(id: id, from: offset, onLine: { [weak self] line, end in
            self?.consume(line, end: end)
        }, onExit: { [weak self] status, detail in
            self?.handleExit(status: status, detail: detail)
        })
    }

    private func write(_ message: JSON) {
        guard running, let hostID, let data = try? message.encoded() else { return }
        HostClient.shared.write(id: hostID, data)
    }

    /// Sends a request and waits for its reply's `result`.
    @discardableResult
    func request(_ method: String, _ params: JSON) async throws -> JSON {
        guard running else { throw GeminiError(message: "Gemini isn't running.") }
        let id = "\(idPrefix)\(nextID)"
        nextID += 1
        return try await withCheckedThrowingContinuation { continuation in
            pending[id] = continuation
            write(["jsonrpc": "2.0", "id": .string(id), "method": .string(method), "params": params])
        }
    }

    /// Sends a request without waiting, so it stays in order with what's sent after it.
    @discardableResult
    func requestNow(_ method: String, _ params: JSON) -> String? {
        guard running else { return nil }
        let id = "\(idPrefix)\(nextID)"
        nextID += 1
        write(["jsonrpc": "2.0", "id": .string(id), "method": .string(method), "params": params])
        return id
    }

    func notify(_ method: String, _ params: JSON) {
        write(["jsonrpc": "2.0", "method": .string(method), "params": params])
    }

    /// Answers one of agy's requests (a permission prompt).
    func respond(to id: JSON, _ result: JSON) {
        write(["jsonrpc": "2.0", "id": id, "result": result])
    }

    func respondError(to id: JSON, code: Int, message: String) {
        write(["jsonrpc": "2.0", "id": id, "error": ["code": .number(Double(code)), "message": .string(message)]])
    }

    /// Stops the process and removes its log.
    func terminate() {
        onExit = nil
        if let hostID { HostClient.shared.kill(id: hostID, forget: true) }
        failPending()
        running = false
        hostID = nil
    }

    private func consume(_ line: Data, end: Int) {
        defer { offset = end }
        guard !line.isEmpty, let message = try? JSON.parse(line) else { return }
        if message["method"] == nil, let id = message["id"]?.string, let continuation = pending.removeValue(forKey: id) {
            if let error = message["error"] {
                continuation.resume(throwing: GeminiError(message: error["message"]?.string ?? "Gemini refused the request."))
            } else {
                continuation.resume(returning: message["result"] ?? .null)
            }
            return
        }
        // A reply to a request sent without waiting (or from an earlier attach): nothing to do,
        // except a prompt's reply, which ends the turn.
        onMessage?(message)
    }

    private func handleExit(status: Int32, detail: String) {
        guard running else { return }
        running = false
        failPending()
        if let hostID { HostClient.shared.forget(id: hostID) }
        onExit?(status, detail)
    }

    private func failPending() {
        let error = GeminiError(message: "Gemini stopped.")
        for (_, continuation) in pending { continuation.resume(throwing: error) }
        pending = [:]
    }
}

/// agy's models and efforts, as `session/new` reports them (`configOptions`). Kept from the
/// last session started or explicit refresh, with a built-in list until then.
@MainActor
@Observable
final class GeminiModels {
    static let shared = GeminiModels()

    struct Model: Equatable, Hashable, Identifiable {
        var id: String
        var name: String
    }

    /// The default, before any session reported its own list (agy 1.5.29, 2026-12-11).
    private(set) var models: [Model] = [
        .init(id: "gemini-4-neon", name: "Gemini 4 Neon"),
        .init(id: "gemini-4-carbon", name: "Gemini 4 Carbon"),
        .init(id: "gemini-4-hydrogen", name: "Gemini 4 Hydrogen"),
        .init(id: "gemini-pro-orchestrator-neon", name: "Orchestrator (Neon)"),
        .init(id: "gemini-pro-orchestrator", name: "Orchestrator (Carbon)"),
        .init(id: "gemini-pro-orchestrator-argon", name: "Orchestrator (Argon)"),
    ]
    private(set) var efforts = ["low", "medium", "high", "xhigh"]
    private(set) var defaultModel = "gemini-4-neon"
    private(set) var defaultEffort = "high"
    @ObservationIgnored private var refreshing = false
    @ObservationIgnored private var loadedAt = Date.distantPast

    /// agy also offers Claude and GPT models; Chatterbox has its own agents for those.
    static func isGemini(_ id: String) -> Bool { id.hasPrefix("gemini") }

    func name(_ id: String?) -> String {
        guard let id else { return models.first { $0.id == defaultModel }?.name ?? "Gemini" }
        return models.first { $0.id == id }?.name ?? id
    }

    /// Takes the lists from a `session/new` or `session/load` reply.
    func update(from result: JSON) {
        for option in result["configOptions"]?.array ?? [] {
            let values = (option["options"]?.array ?? []).compactMap { o -> Model? in
                guard let value = o["value"]?.string else { return nil }
                return Model(id: value, name: o["name"]?.string ?? value)
            }
            switch option["id"]?.string {
            case "model":
                let gemini = values.filter { Self.isGemini($0.id) }
                if !gemini.isEmpty {
                    models = gemini
                    loadedAt = Date()
                }
                if let current = option["currentValue"]?.string, Self.isGemini(current) {
                    defaultModel = current
                }
            case "thought_level":
                if !values.isEmpty { efforts = values.map(\.id) }
                if let current = option["currentValue"]?.string, !current.isEmpty {
                    defaultEffort = current
                }
            default: break
            }
        }
    }

    /// Probes `agy acp` (`initialize` + `session/new`) directly to refresh live Gemini models and efforts.
    func refresh(force: Bool = false) async {
        guard !refreshing, force || Date().timeIntervalSince(loadedAt) > 3600 else { return }
        guard let agy = GeminiACPProcess.locateBinary() else { return }
        refreshing = true
        defer { refreshing = false }
        let env = GeminiBackground.environment()
        let result: JSON? = await Task.detached(priority: .utility) { () -> JSON? in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: agy)
            process.arguments = ["acp"]
            process.environment = env
            process.currentDirectoryURL = FileManager.default.temporaryDirectory
            let stdinPipe = Pipe(), stdoutPipe = Pipe()
            process.standardInput = stdinPipe
            process.standardOutput = stdoutPipe
            process.standardError = FileHandle.nullDevice
            guard (try? process.run()) != nil else { return nil }
            let deadline = DispatchWorkItem { if process.isRunning { process.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + 20, execute: deadline)
            defer {
                deadline.cancel()
                if process.isRunning { process.terminate() }
            }
            func writeJSON(_ obj: [String: Any]) {
                guard let data = try? JSONSerialization.data(withJSONObject: obj) else { return }
                var line = data
                line.append(0x0A)
                try? stdinPipe.fileHandleForWriting.write(contentsOf: line)
            }
            writeJSON([
                "jsonrpc": "2.0", "id": 1, "method": "initialize",
                "params": ["protocolVersion": 1, "clientCapabilities": [:]]
            ])
            let handle = stdoutPipe.fileHandleForReading
            var buffer = Data()
            while true {
                let chunk = handle.availableData
                if chunk.isEmpty { break }
                buffer.append(chunk)
                while let nl = buffer.firstIndex(of: 0x0A) {
                    let line = buffer[..<nl]
                    buffer.removeSubrange(...nl)
                    guard !line.isEmpty, let msg = try? JSON.parse(Data(line)) else { continue }
                    if msg["id"]?.int == 1 {
                        writeJSON([
                            "jsonrpc": "2.0", "id": 2, "method": "session/new",
                            "params": ["cwd": FileManager.default.temporaryDirectory.path, "mcpServers": []]
                        ])
                    } else if msg["id"]?.int == 2 {
                        return msg["result"]
                    }
                }
            }
            return nil
        }.value
        if let result {
            update(from: result)
        }
    }
}

/// Environment for an unattended `agy -p` run (the usage check, Next Steps). When agy can't
/// read its sign-in (its Keychain read sometimes times out after 5 s, mostly overnight), print
/// mode starts a Google sign-in and opens it with `open URL`; nobody is there to click it, so
/// each run left a "Choose an account" tab in the browser. agy finds `open` on PATH, so a
/// folder whose `open` does nothing goes first: the run fails quietly ("authentication failed
/// or timed out") and the next one tries again. Chats (`agy acp`) don't use this.
enum GeminiBackground {
    static func environment(_ base: [String: String] = BinaryLocator.environment) -> [String: String] {
        var env = base
        if let folder = noBrowserFolder() {
            env["PATH"] = folder + ":" + (env["PATH"] ?? "")
        }
        return env
    }

    /// A folder holding an `open` that does nothing, made (or remade) on demand.
    static func noBrowserFolder() -> String? {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent("chatterbox-agy-no-browser", isDirectory: true)
        let open = folder.appendingPathComponent("open")
        if !fm.isExecutableFile(atPath: open.path) {
            try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
            let script = "#!/bin/sh\n# Chatterbox: unattended agy runs must not open a browser sign-in.\nexit 0\n"
            guard (try? Data(script.utf8).write(to: open, options: .atomic)) != nil,
                  (try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: open.path)) != nil
            else { return nil }
        }
        return folder.path
    }
}

/// Gemini's account limits, from `agy -p /usage --output-format json` (no model call; a
/// second or two). Read when the service starts, every ten minutes, after each Gemini reply,
/// and when the phone opens Usage; at most once a minute.
@MainActor
final class GeminiUsage {
    static let shared = GeminiUsage()
    private var lastRun: Date?
    private var running = false
    private var timer: Timer?

    /// Every ten minutes from now (the service).
    func start() {
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 600, repeats: true) { _ in
            MainActor.assumeIsolated { GeminiUsage.shared.refresh() }
        }
    }

    func refreshIfStale() { if lastRun.map({ Date().timeIntervalSince($0) > 60 }) ?? true { refresh() } }

    func refresh() {
        guard !running, let agy = GeminiACPProcess.locateBinary() else { return }
        running = true
        lastRun = Date()
        let environment = GeminiBackground.environment()
        Task {
            let data = await Task.detached(priority: .utility) { () -> Data? in
                let process = Process()
                process.executableURL = URL(fileURLWithPath: agy)
                process.arguments = ["-p", "/usage", "--output-format", "json"]
                process.environment = environment
                process.currentDirectoryURL = FileManager.default.temporaryDirectory
                let output = Pipe()
                process.standardOutput = output
                process.standardError = FileHandle.nullDevice
                process.standardInput = FileHandle.nullDevice
                guard (try? process.run()) != nil else { return nil }
                let deadline = DispatchWorkItem { if process.isRunning { process.terminate() } }
                DispatchQueue.global().asyncAfter(deadline: .now() + 60, execute: deadline)
                let data = output.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                deadline.cancel()
                return data
            }.value
            running = false
            guard let data, let reply = try? JSON.parse(data) else { return }
            UsageLimits.shared.updateGemini(reply["command"]?["data"])
        }
    }
}

/// Which Google account agy is signed in as, for Usage (Mac and phone).
enum GeminiSignIn {
    private struct LogStamp: Equatable {
        let name: String
        let mtimeSec: Int
        let mtimeNsec: Int
        let size: Int64
    }

    private static let lock = NSLock()
    private nonisolated(unsafe) static var cached: (stamp: LogStamp?, email: String?)?

    private nonisolated static func readTail(_ url: URL, maxBytes: Int = 256 * 1024) -> String? {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? fh.close() }
        let end = (try? fh.seekToEnd()) ?? 0
        let start = end > UInt64(maxBytes) ? end - UInt64(maxBytes) : 0
        try? fh.seek(toOffset: start)
        guard let data = try? fh.readToEnd() else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// The Google account agy last signed in as, from its own log ("authenticated successfully
    /// as …"); nil when it hasn't said. Cached by the newest log's `(name, mtime, size)`.
    nonisolated static var email: String? {
        let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini/antigravity-cli/log")
        let entries = ((try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey]
        )) ?? []).filter { $0.lastPathComponent.hasPrefix("cli-") }
        var ranked: [(url: URL, date: Date, stamp: LogStamp)] = []
        ranked.reserveCapacity(entries.count)
        for url in entries {
            var st = stat()
            guard stat(url.path, &st) == 0 else { continue }
            let stamp = LogStamp(name: url.lastPathComponent, mtimeSec: st.st_mtimespec.tv_sec,
                                 mtimeNsec: st.st_mtimespec.tv_nsec, size: st.st_size)
            let date = Date(timeIntervalSince1970: Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1e9)
            ranked.append((url, date, stamp))
        }
        ranked.sort { $0.date > $1.date }
        let newestStamp = ranked.first?.stamp
        lock.lock()
        if let hit = cached, hit.stamp == newestStamp {
            lock.unlock()
            return hit.email
        }
        lock.unlock()
        let marker = "authenticated successfully as "
        var found: String? = nil
        for entry in ranked.prefix(8) {
            guard let text = readTail(entry.url) else { continue }
            if let range = text.range(of: marker, options: .backwards) {
                let rest = text[range.upperBound...].prefix { !$0.isWhitespace }
                if rest.contains("@") { found = String(rest); break }
            }
        }
        lock.lock()
        cached = (newestStamp, found)
        lock.unlock()
        return found
    }
}
