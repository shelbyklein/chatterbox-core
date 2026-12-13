import CryptoKit
import Foundation

/// A chat's tools (ToolScopes) as each agent takes them. Claude Code: a generated
/// `--mcp-config` file, `--disallowedTools=` for what's off, and a generated plugin folder for
/// added skills (`--plugin-dir`). Codex: entries in the thread's config. A chat with nothing
/// set gets none of these, so it launches as before.
extension ChatSession {
    /// Where generated per-chat files go; readable only by this user.
    static var toolFilesFolder: URL { RuntimePaths.data.appendingPathComponent("ToolConfigs", isDirectory: true) }

    /// The ordinary provider sandbox stays read-only. Only this bundled helper
    /// can save Sidechat documents, with the owner fixed at process launch.
    var sidechatServer: ToolServer? {
        guard record.isReadOnlySidechat, let parent = record.sidechatOf, runMachine == nil else { return nil }
        let script = Self.sidechatScript
        return ToolServer(id: id, name: "chatterbox_sidechat", kind: .command,
                          command: "/usr/bin/python3",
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
    static func activeSkillPaths(_ tools: EffectiveTools, for backend: Backend) -> [(String, String)] {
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

