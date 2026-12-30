import Foundation

/// The retry envelope is separate from the body, so every mobile mutation uses the same
/// protection, including creates, forks, approvals and settings.
enum CompanionRetry {
    static let operationHeader = "X-Chatterbox-Operation"
    static let incarnationHeader = "X-Chatterbox-Incarnation"
    static let issuedHeader = "X-Chatterbox-Issued"
    static let versionHeader = "X-Chatterbox-Mutation-Version"
    static let version = "1"
    static let lifetime: TimeInterval = 600
    static let uncertain = "The Mac may have applied this action, but its reply couldn't be confirmed. Refresh and check the session before trying again."

    struct Failure: LocalizedError {
        var message: String
        var errorDescription: String? { message }
    }

    nonisolated static func decode<T: Decodable>(_ type: T.Type, data: Data, method: String) throws -> T {
        do { return try Companion.makeDecoder().decode(type, from: data) }
        catch {
            // A 200 with an unreadable body still may represent an applied mutation.
            if method != "GET" && method != "HEAD" { throw Failure(message: uncertain) }
            throw error
        }
    }

    nonisolated static func decodeOffMain<T: Decodable & Sendable>(_ type: T.Type, data: Data, method: String) async throws -> T {
        try await Task.detached(priority: .userInitiated) {
            try Self.decode(type, data: data, method: method)
        }.value
    }

    /// Preflight each endpoint before a mutation. A fallback must support the protocol and
    /// belong to the same running server, or it must not receive the uncertain POST.
    /// `checkFirst`: a read with a long wait (an image, a file) first asks that address the
    /// quick probe, so a dead one (home Wi-Fi when away) costs seconds, not the read's minute.
    @MainActor static func load(
        hosts: [String], method: String,
        request: @MainActor (String, Bool) -> URLRequest,
        validate: @MainActor (Data, URLResponse) throws -> Void,
        checkFirst: @MainActor (String) -> Bool = { _ in false },
        send: @MainActor (URLRequest) async throws -> (Data, URLResponse) = { try await URLSession.shared.data(for: $0) }
    ) async throws -> (data: Data, host: String) {
        let mutation = method != "GET" && method != "HEAD"
        let operation = UUID().uuidString
        var incarnation: String?
        var issued: String?
        var attempted = false
        var lastError: Error = Failure(message: "No saved Mac address is available.")
        func checkCancellation() throws {
            if mutation && attempted && Task.isCancelled { throw Failure(message: uncertain) }
            try Task.checkCancellation()
        }
        for host in hosts {
            try checkCancellation()
            var outgoing = request(host, false)
            if !mutation, checkFirst(host) {
                do { _ = try await send(request(host, true)) }
                catch {
                    try checkCancellation()
                    lastError = error
                    continue
                }
            }
            if mutation {
                let capability: (Data, URLResponse)
                do { capability = try await send(request(host, true)) }
                catch {
                    try checkCancellation()
                    lastError = error
                    continue // Only a GET was attempted at this address.
                }
                try validate(capability.0, capability.1)
                let http = capability.1 as? HTTPURLResponse
                let supported = http?.value(forHTTPHeaderField: versionHeader) == version
                let epoch = http?.value(forHTTPHeaderField: incarnationHeader)
                let time = http?.value(forHTTPHeaderField: issuedHeader)
                let valid = supported && epoch.flatMap(UUID.init(uuidString:)) != nil && time.flatMap(Double.init)?.isFinite == true
                if attempted && (!valid || epoch != incarnation) { throw Failure(message: uncertain) }
                if !attempted, valid { incarnation = epoch; issued = time }
                if let incarnation, let issued {
                    outgoing.setValue(operation, forHTTPHeaderField: operationHeader)
                    outgoing.setValue(incarnation, forHTTPHeaderField: incarnationHeader)
                    outgoing.setValue(issued, forHTTPHeaderField: issuedHeader)
                }
            }
            try checkCancellation()
            let reply: (Data, URLResponse)
            do {
                attempted = true
                reply = try await send(outgoing)
            } catch {
                // A cancelled mutation may already have reached the Mac, too.
                if mutation && (incarnation == nil || Task.isCancelled) { throw Failure(message: uncertain) }
                try Task.checkCancellation()
                lastError = error
                continue
            }
            // HTTP failures are definitive; never retry those against another address.
            try validate(reply.0, reply.1)
            return (reply.0, host)
        }
        if mutation && attempted { throw Failure(message: uncertain) }
        throw lastError
    }

    /// The first address to answer a quick check, for a download that then waits on it alone.
    /// Each is asked a moment after the one before, not after it gives up: away from home on
    /// Wi-Fi, a phone may hold eight home addresses that will never answer ahead of the one that
    /// will. The head start keeps the home network ahead of the internet when both work.
    nonisolated static func firstAnswering(_ hosts: [String], headStart: Duration = .milliseconds(150),
                                           check: @escaping @Sendable (String) async throws -> Void) async throws -> String {
        try await withThrowingTaskGroup(of: Result<String, any Error>.self) { group in
            for (index, host) in hosts.enumerated() {
                group.addTask {
                    try await Task.sleep(for: headStart * index)
                    do { try await check(host); return .success(host) }
                    catch { return .failure(error) }
                }
            }
            defer { group.cancelAll() }
            var lastError: any Error = Failure(message: "No saved Mac address is available.")
            while let answer = try await group.next() {
                switch answer {
                case .success(let host): return host
                case .failure(let error): lastError = error
                }
            }
            try Task.checkCancellation()
            throw lastError
        }
    }

    /// A phone's saved Mac addresses after the Mac says which it has now: its new ones join,
    /// and old home-network numbers it no longer has go (a phone that only ever added them
    /// waited on each dead one). Kept whatever the Mac says: Tailscale addresses (the way back
    /// from away, even if Tailscale is off on the Mac for a moment) and names (Mac.local).
    static func prunedHosts(_ hosts: [String], current: [String], isTailscale: (String) -> Bool) -> [String] {
        func isNumber(_ host: String) -> Bool { host.contains(":") || host.split(separator: ".").allSatisfy { Int($0) != nil } }
        guard !current.isEmpty else { return hosts }
        var kept = hosts.filter { current.contains($0) || isTailscale($0) || !isNumber($0) }
        for address in current where !kept.contains(address) { kept.append(address) }
        return kept
    }
}
