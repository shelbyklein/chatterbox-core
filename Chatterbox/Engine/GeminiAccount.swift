import Foundation

/// Switches the Google account Gemini chats use (Settings → Gemini → Switch Google Account…;
/// Shelby, 2026-12-09). agy keeps its one sign-in in the login Keychain (service "gemini",
/// account "antigravity", written through `/usr/bin/security`, so that tool reads it back
/// without a prompt). Switching sets that sign-in aside, runs agy once so it opens Google's
/// account chooser in the browser (it does that by itself when it has no sign-in), and puts
/// the old sign-in back if no new one arrives. The token only ever passes through memory and
/// `security -i`'s stdin: never a log, a file, or a command line.
enum GeminiAccount {
    struct Item { var service: String; var account: String }
    /// The Keychain entry agy signs in to; tests point it elsewhere.
    nonisolated(unsafe) static var item = Item(service: "gemini", account: "antigravity")
    /// How long to wait for the sign-in in the browser.
    nonisolated(unsafe) static var signInTimeout: TimeInterval = 300

    enum Outcome: Equatable {
        case switched
        /// No new sign-in arrived; the old one is back (detail says why).
        case kept(String)
        case failed(String)
    }

    static var isSignedIn: Bool { read() != nil }

    /// Sets the current sign-in aside, has agy open Google's account chooser, and waits.
    static func switchAccount(agy: String) async -> Outcome {
        let previous = read()
        if previous != nil {
            guard security(["delete-generic-password", "-s", item.service, "-a", item.account]).status == 0 else {
                return .failed("Couldn't set the current Google sign-in aside in the Keychain.")
            }
        }
        let status = await runSignIn(agy: agy)
        if read() != nil, status == 0 { return .switched }
        // Nothing new (cancelled, closed, or timed out): leave things as they were.
        if read() == nil, let previous { restore(previous) }
        let why = status == nil ? "The sign-in timed out." : "The sign-in was cancelled or didn't finish."
        return previous == nil ? .failed(why) : .kept(why + " Gemini still uses the account it had.")
    }

    /// agy with the real `open` (the background runs swap in a no-op one), asking for /usage:
    /// signed out, it starts Google's sign-in first. Nil when it timed out.
    private static func runSignIn(agy: String) async -> Int32? {
        let timeout = signInTimeout
        return await Task.detached(priority: .userInitiated) { () -> Int32? in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: agy)
            process.arguments = ["-p", "/usage", "--output-format", "json"]
            process.environment = BinaryLocator.environment
            process.currentDirectoryURL = FileManager.default.temporaryDirectory
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            process.standardInput = FileHandle.nullDevice
            guard (try? process.run()) != nil else { return 1 }
            let deadline = Date().addingTimeInterval(timeout)
            while process.isRunning, Date() < deadline { try? await Task.sleep(for: .milliseconds(250)) }
            if process.isRunning { process.terminate(); return nil }
            return process.terminationStatus
        }.value
    }

    // MARK: Keychain, through /usr/bin/security

    private static func read() -> String? {
        let result = security(["find-generic-password", "-s", item.service, "-a", item.account, "-w"])
        guard result.status == 0 else { return nil }
        let value = result.output.trimmingCharacters(in: .newlines)
        return value.isEmpty ? nil : value
    }

    private static func restore(_ value: String) {
        // Interactive mode reads the command from stdin, keeping the value off the command line.
        let quoted = "\"" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
        let command = "add-generic-password -U -s \"\(item.service)\" -a \"\(item.account)\" -w \(quoted)\n"
        _ = security(["-i"], input: command)
    }

    @discardableResult
    private static func security(_ arguments: [String], input: String? = nil) -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = arguments
        let output = Pipe(), inPipe = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = input == nil ? FileHandle.nullDevice : inPipe
        guard (try? process.run()) != nil else { return (1, "") }
        if let input {
            inPipe.fileHandleForWriting.write(Data(input.utf8))
            try? inPipe.fileHandleForWriting.close()
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}
