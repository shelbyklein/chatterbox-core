import AppKit
import Foundation

/// Switches the Google account Gemini chats use (Settings → Gemini → Switch Google Account…;
/// Shelby, 2026-12-09). agy keeps its one sign-in in the login Keychain (service "gemini",
/// account "antigravity", written through `/usr/bin/security`, so that tool reads it back
/// without a prompt). Switching sets that sign-in aside and opens `agy` in Terminal: signed
/// out, it shows Google's sign-in link and takes the code Google hands back (a background run
/// has nowhere to paste it; the first version timed out on exactly that). Chatterbox waits for
/// the new sign-in to land in the Keychain, and puts the old one back if none does. The token
/// only ever passes through memory and `security -i`'s stdin: never a log, a file, or a
/// command line.
enum GeminiAccount {
    struct Item { var service: String; var account: String }
    /// The Keychain entry agy signs in to; tests point it elsewhere.
    nonisolated(unsafe) static var item = Item(service: "gemini", account: "antigravity")
    /// How long to wait for the sign-in.
    nonisolated(unsafe) static var signInTimeout: TimeInterval = 600

    enum Outcome: Equatable {
        case switched
        /// No new sign-in arrived; the old one is back (detail says why).
        case kept(String)
        case failed(String)
    }

    static var isSignedIn: Bool { read() != nil }


    /// Sets the current sign-in aside, starts agy's sign-in with `launch` (Terminal by default),
    /// and waits for a new one. Cancelling the task puts the old sign-in back.
    static func switchAccount(agy: String, launch: (String) -> Bool = openInTerminal) async -> Outcome {
        let previous = read()
        if previous != nil {
            guard security(["delete-generic-password", "-s", item.service, "-a", item.account]).status == 0 else {
                return .failed("Couldn't set the current Google sign-in aside in the Keychain.")
            }
        }
        func giveBack(_ why: String) -> Outcome {
            if read() == nil, let previous { restore(previous) }
            return previous == nil ? .failed(why) : .kept(why + " Gemini still uses the account it had.")
        }
        guard launch(agy) else { return giveBack("Couldn't open Terminal for the sign-in.") }
        let deadline = Date().addingTimeInterval(signInTimeout)
        while Date() < deadline {
            if read() != nil { return .switched }
            if Task.isCancelled { return giveBack("Cancelled.") }
            try? await Task.sleep(for: .seconds(1))
        }
        return read() != nil ? .switched : giveBack("The sign-in timed out.")
    }

    /// Opens Terminal on a small script that runs agy (a .command file opens in Terminal with no
    /// automation permission needed). The agy path goes in single quotes.
    static func openInTerminal(agy: String) -> Bool {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("chatterbox-gemini-sign-in", isDirectory: true)
        let script = folder.appendingPathComponent("Sign in to Gemini.command")
        let quoted = "'" + agy.replacingOccurrences(of: "'", with: "'\\''") + "'"
        let text = """
        #!/bin/zsh
        clear
        echo "Chatterbox: sign in to Gemini with the Google account you want."
        echo "Choose Log in with Google, open the link, then paste the code Google gives you here."
        echo "Once it says you're signed in, type /quit (or press Control-C twice) and close this window."
        echo
        cd ~ && exec \(quoted)

        """
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(text.utf8).write(to: script, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        } catch { return false }
        return NSWorkspace.shared.open(script)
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
