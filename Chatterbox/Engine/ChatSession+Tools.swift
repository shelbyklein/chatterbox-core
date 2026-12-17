import CryptoKit
import Foundation

/// A chat's tools (ToolScopes) as each agent takes them. Claude Code: a generated
/// `--mcp-config` file, `--disallowedTools=` for what's off, and a generated plugin folder for
/// added skills (`--plugin-dir`). Codex: entries in the thread's config. A chat with nothing
/// set gets none of these, so it launches as before.
extension ChatSession {
    /// Where generated per-chat files go; readable only by this user.
    static var toolFilesFolder: URL { RuntimePaths.data.appendingPathComponent("ToolConfigs", isDirectory: true) }

    /// This Sidechat's own writable folder (`~/Chatterbox/Sidechats/<id>/`), shared by direct
    /// file tools and the `chatterbox_sidechat` helper. Nil for non-Sidechats or remote PC chats.
    var sidechatWorkspaceURL: URL? {
        guard record.isReadOnlySidechat, runMachine == nil else { return nil }
        return RuntimePaths.sidechatsDirectory.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    /// Creates this Sidechat's writable folder on demand and returns its URL.
    @discardableResult
    func ensureSidechatWorkspace() -> URL? {
        guard let dir = sidechatWorkspaceURL else { return nil }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return dir
    }

    /// Bundled stdio helper for saving Sidechat documents and messaging other sessions.
    var sidechatServer: ToolServer? {
        guard record.isReadOnlySidechat, let parent = record.sidechatOf, runMachine == nil else { return nil }
        let script = Self.sidechatScript
        return ToolServer(id: id, name: "chatterbox_sidechat", kind: .command,
                          command: Flavor.current.studioCommandDirectory.map { $0 + "/python3" } ?? "/usr/bin/python3",
                          args: ["-I", script.path, RuntimePaths.sidechatsDirectory.path,
                                 RuntimePaths.data.path, id.uuidString, parent.uuidString])
    }

    // Both the app and its embedded service run out of Contents/MacOS.
    // Never look up executable code relative to the project being inspected.
    private static let sidechatScript: URL = {
        if let executable = Bundle.main.executableURL {
            let script = executable.deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Resources/bin/sidechat-tools")
            if FileManager.default.isExecutableFile(atPath: script.path) { return script }
        }
        return URL(fileURLWithPath: "/Applications/\(Flavor.current.appName).app/Contents/Resources/bin/sidechat-tools")
    }()

    // MARK: Claude

    /// The servers this chat adds, as an `--mcp-config` file (values from Secrets stay out of
    /// the command line). nil when there are none.
    func claudeToolsMCPConfigFile(_ tools: EffectiveTools) -> String? {
        let servers = tools.servers(for: .claude)
        guard !servers.isEmpty else { return nil }
        var specs: [String: JSON] = [:]
        for server in servers {
            switch server.kind {
            case .command:
                var spec: [String: JSON] = ["command": .string(server.command), "args": .array(server.args.map { .string($0) })]
                let env = Self.serverEnvironment(server)
                if !env.isEmpty { spec["env"] = .object(env.mapValues { .string($0) }) }
                specs[server.name] = .object(spec)
            case .url:
                var spec: [String: JSON] = ["type": .string("http"), "url": .string(server.url)]
                if let token = server.bearerSecret.flatMap({ SecretVault.shared.value(forVariable: $0) }) {
                    spec["headers"] = ["Authorization": .string("Bearer " + token)]
                }
                specs[server.name] = .object(spec)
            }
        }
        let file = Self.toolFilesFolder.appendingPathComponent("claude-\(id.uuidString).json")
        do {
            try FileManager.default.createDirectory(at: Self.toolFilesFolder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let data = try JSONEncoder().encode(JSON.object(["mcpServers": .object(specs)]))
            try data.write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            return file.path
        } catch {
            RuntimeHooks.note("Couldn't write the tools for \u{201C}\(title)\u{201D}: \(error.localizedDescription)")
            return nil
        }
    }

    /// What's turned off, as Claude Code tool rules: a server's or connector's tools, a skill.
    static func claudeDisallowedTools(_ tools: EffectiveTools) -> [String] {
        tools.off.sorted().compactMap { key in
            if key.hasPrefix("server:") { return "mcp__" + claudeToolName(String(key.dropFirst("server:".count))) }
            if key.hasPrefix("connector:") { return "mcp__claude_ai_" + claudeToolName(String(key.dropFirst("connector:".count))) }
            if key.hasPrefix("skill:") { return "Skill(\(key.dropFirst("skill:".count)))" }
            return nil
        }
    }

    /// Claude Code's tool-name form of a server name: anything but letters, digits, - and _ is _.
    static func claudeToolName(_ name: String) -> String {
        name.replacingOccurrences(of: "[^A-Za-z0-9_-]", with: "_", options: .regularExpression)
    }

    /// Added skill folders, as a plugin Claude Code loads: its skills/ links to each skill.
    func claudeToolsPluginDir(_ tools: EffectiveTools) -> String? {
        let skills = Self.activeSkillPaths(tools, for: .claude)
        guard !skills.isEmpty else { return nil }
        let key = SHA256.hash(data: Data(skills.map { "\($0.0)=\($0.1)" }.joined(separator: "\n").utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
        let root = Self.toolFilesFolder.appendingPathComponent("skills-\(key)", isDirectory: true)
        let fm = FileManager.default
        if !fm.fileExists(atPath: root.appendingPathComponent(".claude-plugin/plugin.json").path) {
            do {
                try fm.createDirectory(at: root.appendingPathComponent(".claude-plugin"), withIntermediateDirectories: true)
                try fm.createDirectory(at: root.appendingPathComponent("skills"), withIntermediateDirectories: true)
                let manifest = #"{"name":"chatterbox-tools","version":"1.0.0","description":"Skills added in Chatterbox's Tools settings"}"#
                try Data(manifest.utf8).write(to: root.appendingPathComponent(".claude-plugin/plugin.json"))
                for (name, path) in skills {
                    try? fm.createSymbolicLink(atPath: root.appendingPathComponent("skills/\(name)").path, withDestinationPath: path)
                }
            } catch { return nil }
        }
        return root.path
    }

    /// Active skills from the canonical Skills Directory (`tools.skills`) plus any legacy/custom
    /// `skillFolders` for `backend`, deduplicated by slug and excluding skills turned off at an effective level.
    nonisolated static func activeSkillPaths(_ tools: EffectiveTools, for backend: Backend) -> [(String, String)] {
        var result: [(String, String)] = []
        var catalogNames = Set<String>()
        for id in tools.skills(for: backend) where !tools.isOff(ToolKey.skill(id)) {
            guard let path = SkillCatalog.resolvePath(id: id) else { continue }
            result.removeAll { $0.0 == id }
            result.append((id, path))
            catalogNames.insert(id)
        }
        for (name, path) in skillPaths(tools.skillFolders(for: backend)) where !tools.isOff(ToolKey.skill(name)) {
            guard !catalogNames.contains(name) else { continue }
            result.removeAll { $0.0 == name }
            result.append((name, path))
        }
        return result
    }

    /// Each skill in the added folders: a folder holding SKILL.md, or a folder of them.
    nonisolated static func skillPaths(_ folders: [String]) -> [(String, String)] {
        let fm = FileManager.default
        var result: [(String, String)] = []
        for folder in folders {
            if fm.fileExists(atPath: folder + "/SKILL.md") {
                result.append((URL(fileURLWithPath: folder).lastPathComponent, folder))
            } else if let names = try? fm.contentsOfDirectory(atPath: folder) {
                for name in names.sorted() where fm.fileExists(atPath: "\(folder)/\(name)/SKILL.md") { result.append((name, "\(folder)/\(name)")) }
            }
        }
        return result
    }

    /// A command server's environment: its plain values, then its keys from Secrets.
    static func serverEnvironment(_ server: ToolServer) -> [String: String] {
        var env = server.env
        for (name, variable) in server.secretEnv {
            if let value = SecretVault.shared.value(forVariable: variable) { env[name] = value }
        }
        return env
    }

    // MARK: Codex

    /// Match the filesystem paths returned by Codex. Foundation can collapse
    /// /private/tmp back to /tmp even after resolving a symbolic link.
    nonisolated static func codexSkillPath(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// Extra roots are shared by the whole app-server. Register individual skill
    /// directories, never a parent that could pick up unrelated or newly added skills.
    static func codexSkillRoots(in sets: [String: ToolSet]) -> [String] {
        var ids = Set<String>(), folders = Set<String>()
        for set in sets.values {
            ids.formUnion(set.skills.filter { set.skillAgents[$0]?.contains(.codex) ?? true })
            folders.formUnion(set.skillFolders.filter { set.skillFolderAgents[$0]?.contains(.codex) ?? true })
        }
        var paths = Set(ids.compactMap { SkillCatalog.resolvePath(id: $0) })
        paths.formUnion(skillPaths(Array(folders)).map(\.1))
        return Set(paths.filter { $0.hasPrefix("/") }.map { codexSkillPath($0) }).sorted()
    }

    /// Every registered directory has a decision on every thread, even when
    /// a chat has no tools or uses an open model on the same local server.
    static func codexSkillConfig(_ tools: EffectiveTools, roots: [String]) -> [JSON] {
        let active = Set(activeSkillPaths(tools, for: .codex).map { codexSkillPath($0.1) })
        var settings: [JSON] = tools.off.sorted().compactMap { key in
            guard key.hasPrefix("skill:") else { return nil }
            return ["name": .string(String(key.dropFirst("skill:".count))), "enabled": false]
        }
        for root in Set(roots).union(active).sorted() {
            settings.append(["path": .string(root + "/SKILL.md"), "enabled": .bool(active.contains(root))])
        }
        return settings
    }

    /// The provider's cwd-only list cannot represent two chats in the same
    /// project. Keep its native entries and layer this chat's assignments on top.
    var codexSlashCommands: [SlashCommand] {
        guard let settings = record.codex, runMachine == nil else { return [] }
        let server = codexServer
        let tools = record.openModel == nil ? ToolScopes.effective(for: self) : EffectiveTools()
        let local = Self.activeSkillPaths(tools, for: .codex)
        return server.commands(in: settings.folder, adding: local, blocked: tools.off)
    }

    /// Thread config entries: the servers this chat adds, and what it turns off.
    func codexToolsConfig(_ tools: EffectiveTools, codexServers: Set<String>, skillConfig: [JSON]? = nil) -> [String: JSON] {
        var config: [String: JSON] = [:]
        for server in tools.servers(for: .codex) {
            switch server.kind {
            case .command:
                var spec: [String: JSON] = ["command": .string(server.command), "args": .array(server.args.map { .string($0) }), "enabled": true]
                if let cwd = server.cwd { spec["cwd"] = .string(cwd) }
                let env = Self.serverEnvironment(server)
                if !env.isEmpty { spec["env"] = .object(env.mapValues { .string($0) }) }
                config["mcp_servers.\(server.name)"] = .object(spec)
            case .url:
                var spec: [String: JSON] = ["url": .string(server.url), "enabled": true]
                if let token = server.bearerSecret.flatMap({ SecretVault.shared.value(forVariable: $0) }) {
                    spec["http_headers"] = ["Authorization": .string("Bearer " + token)]
                }
                config["mcp_servers.\(server.name)"] = .object(spec)
            }
        }
        for key in tools.off.sorted() {
            if key.hasPrefix("server:") {
                let name = String(key.dropFirst("server:".count))
                // Only Codex's own servers: naming one it doesn't have would make a broken entry.
                if codexServers.contains(name) { config["mcp_servers.\(name).enabled"] = false }
            } else if key == ToolKey.codexApps {
                config["features.apps"] = false
            }
        }
        let skills = skillConfig ?? Self.codexSkillConfig(tools, roots: [])
        if !skills.isEmpty { config["skills.config"] = .array(skills) }
        return config
    }

    // MARK: Gemini

    /// Added skill folders staged as a workspace directory (`<root>/.agents/skills/<name>/`)
    /// passed to `agy acp --add-dir`. `agy --add-dir` ignores symlinked skill folders and
    /// `skills.json`, so each skill directory is cloned/copied as real files (instant on APFS).
    func geminiToolsSkillDir(_ tools: EffectiveTools) -> String? {
        let skills = Self.activeSkillPaths(tools, for: .gemini)
        guard !skills.isEmpty else { return nil }
        let fm = FileManager.default
        var sigParts: [String] = []
        var resolvedSkills: [(String, String)] = []
        for (name, path) in skills {
            let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
            let mtime = (try? fm.attributesOfItem(atPath: resolved + "/SKILL.md")[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            sigParts.append("\(name)=\(resolved)@\(Int64(mtime))")
            resolvedSkills.append((name, resolved))
        }
        let key = SHA256.hash(data: Data(sigParts.joined(separator: "\n").utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
        let root = Self.toolFilesFolder.appendingPathComponent("gemini-skills-\(key)", isDirectory: true)
        let marker = root.appendingPathComponent(".ready")
        if !fm.fileExists(atPath: marker.path) {
            do {
                if fm.fileExists(atPath: root.path) { try? fm.removeItem(at: root) }
                let skillsDir = root.appendingPathComponent(".agents/skills", isDirectory: true)
                try fm.createDirectory(at: skillsDir, withIntermediateDirectories: true)
                for (name, resolved) in resolvedSkills {
                    let dest = skillsDir.appendingPathComponent(name, isDirectory: true)
                    try fm.copyItem(atPath: resolved, toPath: dest.path)
                }
                try Data("ok".utf8).write(to: marker, options: .atomic)
            } catch {
                try? fm.removeItem(at: root)
                return nil
            }
        }
        return root.path
    }

    /// The servers this chat adds for Gemini, in ACP `session/new` / `resume` / `load` format.
    func geminiToolsMCPServers(_ tools: EffectiveTools) -> [JSON] {
        tools.servers(for: .gemini).map { server in
            switch server.kind {
            case .command:
                let env = Self.serverEnvironment(server).sorted { $0.key < $1.key }
                    .map { JSON.object(["name": .string($0.key), "value": .string($0.value)]) }
                return [
                    "name": .string(server.name),
                    "command": .string(server.command),
                    "args": .array(server.args.map { .string($0) }),
                    "env": .array(env),
                ]
            case .url:
                var headers: [JSON] = []
                if let token = server.bearerSecret.flatMap({ SecretVault.shared.value(forVariable: $0) }) {
                    headers.append(["name": "Authorization", "value": .string("Bearer " + token)])
                }
                return [
                    "name": .string(server.name),
                    "type": "http",
                    "url": .string(server.url),
                    "headers": .array(headers),
                ]
            }
        }
    }
}

extension ChatSession {
    /// After a switch: MCP servers the leaving agent used here that the incoming agent has
    /// neither in its own config nor from Chatterbox's Tools for this session, said once as a
    /// notice. Chatterbox's own server and claude.ai connectors (Claude only) are left out.
    @MainActor func noteMissingServers(used items: ArraySlice<DisplayItem>, by leaving: Backend, now incoming: Backend) {
        var used: [String] = []
        for item in items where item.kind == .tool {
            guard let tool = item.tool, tool.hasPrefix("mcp:"),
                  let server = tool.dropFirst(4).split(separator: "/").first.map(String.init),
                  server != "chatterbox", !server.hasPrefix("claude_ai_"), !used.contains(server) else { continue }
            used.append(server)
        }
        guard !used.isEmpty else { return }
        let missing = used.filter { !Self.agentHasServer($0, incoming, session: self) }
        guard !missing.isEmpty else { return }
        let names = missing.map { "\u{201C}\($0)\u{201D}" }.joined(separator: ", ")
        appendItem(DisplayItem(kind: .notice, text: "\(incoming.label) doesn't have the \(names) MCP server\(missing.count == 1 ? "" : "s") \(leaving.label) was using here. Add \(missing.count == 1 ? "it" : "them") in Settings \u{2192} Tools, or import \(missing.count == 1 ? "it" : "them") from \(leaving.label)'s config."))
    }

    /// Whether `backend` gets an MCP server by this name: its own config, or this session's Tools.
    @MainActor static func agentHasServer(_ name: String, _ backend: Backend, session: ChatSession) -> Bool {
        func same(_ a: String, _ b: String) -> Bool { claudeToolName(a).lowercased() == claudeToolName(b).lowercased() }
        let own: [String] = switch backend {
        case .codex: ToolDiscovery.codexServers(projectFolder: session.record.boundFolder).map(\.name)
        case .claude: ToolDiscovery.claudeServers(projectFolder: session.record.boundFolder).map(\.name)
        case .gemini: ToolDiscovery.geminiServers(projectFolder: session.record.boundFolder).map(\.name)
        }
        let added = ToolScopes.effective(for: session).servers(for: backend).map(\.name)
        return (own + added).contains { same($0, name) }
    }
}

/// Enforces Planning Sidechat boundaries: allows research, network, inspection, and writes inside
/// the Sidechat's own folder (and temp dirs) while hard-blocking edits to project files, git
/// mutations, and build/install commands.
enum SidechatGuard {
    /// Resolves `raw` relative to `base`, expanding `~` and resolving symlinks on the nearest
    /// existing ancestor so symlink escapes cannot bypass folder containment.
    static func resolvePath(_ raw: String, relativeTo base: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let expanded = (trimmed as NSString).expandingTildeInPath
        let url: URL = expanded.hasPrefix("/")
            ? URL(fileURLWithPath: expanded)
            : URL(fileURLWithPath: base).appendingPathComponent(expanded)
        let standardized = url.standardizedFileURL
        var current = standardized
        var tail: [String] = []
        let fm = FileManager.default
        while !fm.fileExists(atPath: current.path) {
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { break }
            tail.append(current.lastPathComponent)
            current = parent
        }
        var resolved = current.resolvingSymlinksInPath().standardizedFileURL
        for component in tail.reversed() {
            resolved.appendPathComponent(component)
        }
        return resolved.standardizedFileURL.path
    }

    /// True only when `raw` resolves inside this Sidechat's folder, or inside a standard temp
    /// directory outside `workingFolder` (so even projects living under `/tmp` stay protected).
    static func isWritablePath(_ raw: String, workingFolder: String, sidechatFolder: String?) -> Bool {
        func inside(_ path: String, root: String) -> Bool {
            let cleanRoot = resolvePath(root, relativeTo: workingFolder)
            guard !cleanRoot.isEmpty else { return false }
            let trimmedRoot = cleanRoot.hasSuffix("/") && cleanRoot.count > 1 ? String(cleanRoot.dropLast()) : cleanRoot
            return path == trimmedRoot || path.hasPrefix(trimmedRoot + "/")
        }
        let resolved = resolvePath(raw, relativeTo: workingFolder)
        guard !resolved.isEmpty else { return false }
        if let sidechatFolder, !sidechatFolder.isEmpty, inside(resolved, root: sidechatFolder) {
            return true
        }
        if !workingFolder.isEmpty, workingFolder != "/", inside(resolved, root: workingFolder) {
            return false
        }
        for tempRoot in ["/tmp", "/private/tmp", NSTemporaryDirectory()] {
            if inside(resolved, root: tempRoot) { return true }
        }
        return false
    }

    static func denyMessage(sidechatFolder: String?) -> String {
        if let sidechatFolder {
            return "This is a Planning Sidechat — project files are read-only and commits/builds/installs are blocked. Save plans, notes, or mockups inside \(sidechatFolder) instead, or send your finished plan upstream to the parent thread."
        }
        return "This is a Planning Sidechat — project files are read-only and commits/builds/installs are blocked. Save plans or mockups in your Sidechat folder and send your finished plan upstream to the parent thread."
    }

    /// True when a shell command attempts git mutations, builds/installs, or file writes outside
    /// the Sidechat folder and temp directories.
    static func blocksShellCommand(_ command: String, workingFolder: String, sidechatFolder: String?) -> Bool {
        let segments = splitShellSegments(command)
        var currentCWD = workingFolder
        for rawSegment in segments {
            let segment = rawSegment.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !segment.isEmpty else { continue }

            // 1. Check output redirections (ignoring harmless stderr/devnull redirects).
            let strippedRedirects = stripBenignRedirects(segment)
            if hasDisallowedRedirect(strippedRedirects, workingFolder: currentCWD, sidechatFolder: sidechatFolder) {
                return true
            }

            let tokens = tokenizeShell(strippedRedirects)
            guard !tokens.isEmpty else { continue }

            // Skip leading env assignments (KEY=VAL) and wrapper commands.
            var index = 0
            while index < tokens.count {
                let t = tokens[index]
                if t.contains("="), !t.hasPrefix("-"), !t.hasPrefix("/"), !t.hasPrefix(".") {
                    index += 1
                    continue
                }
                if ["env", "command", "builtin", "nohup"].contains(t) {
                    index += 1
                    continue
                }
                if t == "nice" {
                    index += 1
                    if index < tokens.count, tokens[index] == "-n", index + 1 < tokens.count { index += 2 }
                    continue
                }
                break
            }
            guard index < tokens.count else { continue }
            let args = Array(tokens[index...])
            let binary = URL(fileURLWithPath: args[0]).lastPathComponent

            // Track cd across chained segments.
            if binary == "cd" {
                let target = args.count > 1 ? args[1] : NSHomeDirectory()
                if target != "-" {
                    currentCWD = resolvePath(target, relativeTo: currentCWD)
                }
                continue
            }

            // 2. Always block build / install / ship scripts and patch tools.
            if ["xcodebuild", "xcodegen", "apply_patch"].contains(binary) { return true }
            if args.contains(where: isBlockedBuildScript) { return true }

            // 3. Block mutating git subcommands.
            if binary == "git" {
                if blocksGitCommand(Array(args.dropFirst())) { return true }
                continue
            }

            // 4. Block file-mutating commands targeting outside the Sidechat folder / temp dirs.
            let rest = Array(args.dropFirst())
            switch binary {
            case "rm", "rmdir", "touch", "truncate", "tee", "mkdir":
                let paths = filePathArgs(rest, valueFlags: binary == "mkdir" ? ["-m"] : (binary == "truncate" ? ["-s"] : (binary == "touch" ? ["-t", "-d", "-r"] : [])))
                if paths.isEmpty || paths.contains(where: { !isWritablePath($0, workingFolder: currentCWD, sidechatFolder: sidechatFolder) }) {
                    return true
                }
            case "chmod", "chown":
                let nonFlags = filePathArgs(rest, valueFlags: [])
                let paths = Array(nonFlags.dropFirst()) // first non-flag is mode/owner
                if paths.isEmpty || paths.contains(where: { !isWritablePath($0, workingFolder: currentCWD, sidechatFolder: sidechatFolder) }) {
                    return true
                }
            case "cp", "ln":
                let dest = destinationPathArg(rest)
                if dest == nil || !isWritablePath(dest!, workingFolder: currentCWD, sidechatFolder: sidechatFolder) {
                    return true
                }
            case "mv":
                let paths = filePathArgs(rest, valueFlags: ["-t"])
                if paths.count < 2 || paths.contains(where: { !isWritablePath($0, workingFolder: currentCWD, sidechatFolder: sidechatFolder) }) {
                    return true
                }
            case "sed", "perl":
                let isInPlace = rest.contains { $0 == "-i" || $0.hasPrefix("-i") || $0 == "--in-place" || $0.hasPrefix("--in-place=") || $0 == "-pi" || $0.hasPrefix("-pi") }
                if isInPlace {
                    // Any in-place sed/perl must target a writable file (last non-flag arg).
                    let candidates = rest.filter { !$0.hasPrefix("-") && !$0.isEmpty }
                    guard let target = candidates.last,
                          isWritablePath(target, workingFolder: currentCWD, sidechatFolder: sidechatFolder) else {
                        return true
                    }
                }
            case "dd":
                if let ofArg = rest.first(where: { $0.hasPrefix("of=") }) {
                    let target = String(ofArg.dropFirst(3))
                    if !isWritablePath(target, workingFolder: currentCWD, sidechatFolder: sidechatFolder) { return true }
                }
            default:
                break
            }
        }
        return false
    }

    private static func isBlockedBuildScript(_ token: String) -> Bool {
        let lower = token.lowercased()
        let blocked = ["scripts/install", "scripts/ship", "scripts/testflight", "scripts/rollback", "scripts/restart-service"]
        return blocked.contains { lower.contains($0) }
    }

    private static func blocksGitCommand(_ args: [String]) -> Bool {
        var i = 0
        while i < args.count {
            let a = args[i]
            if ["-C", "-c", "--git-dir", "--work-tree", "--namespace", "--super-prefix"].contains(a) {
                i += 2; continue
            }
            if a.hasPrefix("-") { i += 1; continue }
            break
        }
        guard i < args.count else { return false }
        let sub = args[i].lowercased()
        let subArgs = Array(args.dropFirst(i + 1))
        let blocked: Set<String> = [
            "commit", "push", "add", "rm", "mv", "checkout", "switch", "reset", "rebase",
            "merge", "cherry-pick", "apply", "am", "clean", "revert", "restore", "pull",
        ]
        if blocked.contains(sub) { return true }
        if sub == "stash" {
            let action = subArgs.first?.lowercased() ?? "push"
            return !["list", "show"].contains(action)
        }
        if sub == "worktree" {
            let action = subArgs.first?.lowercased() ?? "list"
            return ["add", "remove", "prune", "move", "lock", "unlock"].contains(action)
        }
        if sub == "branch" {
            return subArgs.contains { ["-d", "-D", "-m", "-M", "-c", "-C", "--delete", "--move", "--copy"].contains($0) }
        }
        return false
    }

    private static func stripBenignRedirects(_ segment: String) -> String {
        var s = segment
        for benign in ["&>/dev/null", "2>/dev/null", "1>/dev/null", ">/dev/null", "2>&1", "1>&2", ">&2", ">&1"] {
            s = s.replacingOccurrences(of: benign, with: " ")
        }
        return s
    }

    private static func hasDisallowedRedirect(_ segment: String, workingFolder: String, sidechatFolder: String?) -> Bool {
        var inSingle = false
        var inDouble = false
        var escaped = false
        let chars = Array(segment)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if escaped { escaped = false; i += 1; continue }
            if c == "\\" && !inSingle { escaped = true; i += 1; continue }
            if c == "'" && !inDouble { inSingle.toggle(); i += 1; continue }
            if c == "\"" && !inSingle { inDouble.toggle(); i += 1; continue }
            if !inSingle && !inDouble && c == ">" {
                var j = i + 1
                if j < chars.count && (chars[j] == ">" || chars[j] == "|") { j += 1 }
                while j < chars.count && chars[j].isWhitespace { j += 1 }
                var target = ""
                var q: Character?
                while j < chars.count {
                    let ch = chars[j]
                    if let activeQ = q {
                        if ch == activeQ { q = nil } else { target.append(ch) }
                        j += 1
                    } else if ch == "'" || ch == "\"" {
                        q = ch; j += 1
                    } else if ch.isWhitespace || ch == ";" || ch == "&" || ch == "|" {
                        break
                    } else {
                        target.append(ch); j += 1
                    }
                }
                if target == "/dev/null" { i = j; continue }
                if target.hasPrefix("$TMPDIR/") || target.hasPrefix("${TMPDIR}/") { i = j; continue }
                if target.isEmpty || !isWritablePath(target, workingFolder: workingFolder, sidechatFolder: sidechatFolder) {
                    return true
                }
                i = j
                continue
            }
            i += 1
        }
        return false
    }

    private static func splitShellSegments(_ command: String) -> [String] {
        var segments: [String] = []
        var current = ""
        var inSingle = false
        var inDouble = false
        var escaped = false
        let chars = Array(command)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if escaped { current.append(c); escaped = false; i += 1; continue }
            if c == "\\" && !inSingle { current.append(c); escaped = true; i += 1; continue }
            if c == "'" && !inDouble { inSingle.toggle(); current.append(c); i += 1; continue }
            if c == "\"" && !inSingle { inDouble.toggle(); current.append(c); i += 1; continue }
            if !inSingle && !inDouble {
                if c == "\n" || c == ";" {
                    segments.append(current); current = ""; i += 1; continue
                }
                if (c == "&" || c == "|") && i + 1 < chars.count && chars[i + 1] == c {
                    segments.append(current); current = ""; i += 2; continue
                }
                if c == "|" && (i == 0 || chars[i - 1] != ">") {
                    segments.append(current); current = ""; i += 1; continue
                }
            }
            current.append(c)
            i += 1
        }
        if !current.isEmpty { segments.append(current) }
        return segments
    }

    private static func tokenizeShell(_ segment: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var inSingle = false
        var inDouble = false
        var escaped = false
        for c in segment {
            if escaped { current.append(c); escaped = false; continue }
            if c == "\\" && !inSingle { escaped = true; continue }
            if c == "'" && !inDouble { inSingle.toggle(); continue }
            if c == "\"" && !inSingle { inDouble.toggle(); continue }
            if !inSingle && !inDouble && c.isWhitespace {
                if !current.isEmpty { tokens.append(current); current = "" }
                continue
            }
            current.append(c)
        }
        if !current.isEmpty { tokens.append(current) }
        return tokens
    }

    private static func filePathArgs(_ args: [String], valueFlags: Set<String>) -> [String] {
        var paths: [String] = []
        var i = 0
        var afterDashDash = false
        while i < args.count {
            let a = args[i]
            if !afterDashDash {
                if a == "--" { afterDashDash = true; i += 1; continue }
                if valueFlags.contains(a) { i += 2; continue }
                if a.hasPrefix("-") { i += 1; continue }
            }
            if a.hasPrefix(">") || a.hasPrefix("<") { i += 1; continue }
            paths.append(a)
            i += 1
        }
        return paths
    }

    private static func destinationPathArg(_ args: [String]) -> String? {
        for (i, a) in args.enumerated() where a == "-t" && i + 1 < args.count {
            return args[i + 1]
        }
        return filePathArgs(args, valueFlags: ["-t"]).last
    }
}


