import CryptoKit
import Foundation

/// What agents can use, set at four levels: Chatterbox-wide, each Studio or project, and each
/// Desk Agent. A chat gets Chatterbox-wide plus its Studio's or project's set, plus its Agent's
/// set; narrower levels can turn off what they inherit (or turn an inherited item back on),
/// including what the agents load from their own config (see ToolDiscovery). Stored in
/// ToolScopes.json; the app writes it, the app and the background service read it when an agent starts.
struct ToolServer: Codable, Identifiable, Equatable, Hashable {
    enum Kind: String, Codable { case command, url }
    var id = UUID()
    /// The MCP server's name, as the agents see it ("linear").
    var name: String
    var kind: Kind
    var command = ""
    var args: [String] = []
    /// The folder a command server runs in (Codex only); nil: the chat's own.
    var cwd: String?
    var url = ""
    /// Plain environment values.
    var env: [String: String] = [:]
    /// Environment variables filled from Secrets, by the secret's variable: "API_KEY" → "LINEAR_KEY".
    var secretEnv: [String: String] = [:]
    /// For a URL server: a secret sent as its bearer token.
    var bearerSecret: String?
    /// Which agents get it.
    var agents: [Backend] = Backend.allCases
    var enabled = true

    /// Letters, digits, - and _: what both agents accept as a server name.
    static func cleanName(_ text: String) -> String {
        text.lowercased().replacingOccurrences(of: "[^a-z0-9_-]+", with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }
}

/// One level's set.
struct ToolSet: Codable, Equatable {
    /// Servers this level adds (connectors by URL are servers too).
    var servers: [ToolServer] = []
    /// What this level turns off, from levels above or the agents' own config: keys from
    /// `ToolKey` ("server:inspo", "connector:Gmail", "skill:impeccable", "apps:codex").
    var off: [String] = []
    /// What this level turns back on when a broader level turned it off: same keys as `off`.
    var on: [String] = []
    /// Canonical skill slugs from `~/Chatterbox/Skills/<slug>` selected at this level.
    var skills: [String] = []
    /// Optional per-skill provider filter for `skills`; missing means all providers (Claude, Codex, Gemini).
    var skillAgents: [String: [Backend]] = [:]
    /// Legacy/custom skill folders this level adds (each holds <name>/SKILL.md).
    var skillFolders: [String] = []
    /// A folder only some agents get ("Share with Codex" on a Claude-only skill); missing: all.
    var skillFolderAgents: [String: [Backend]] = [:]

    var isEmpty: Bool { servers.isEmpty && off.isEmpty && on.isEmpty && skills.isEmpty && skillFolders.isEmpty }

    init(
        servers: [ToolServer] = [],
        off: [String] = [],
        on: [String] = [],
        skills: [String] = [],
        skillAgents: [String: [Backend]] = [:],
        skillFolders: [String] = [],
        skillFolderAgents: [String: [Backend]] = [:]
    ) {
        self.servers = servers
        self.off = off
        self.on = on
        self.skills = skills
        self.skillAgents = skillAgents
        self.skillFolders = skillFolders
        self.skillFolderAgents = skillFolderAgents
    }
    // Older files have no `on`, `skills`, `skillAgents`, or `skillFolderAgents`.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        servers = try c.decodeIfPresent([ToolServer].self, forKey: .servers) ?? []
        off = try c.decodeIfPresent([String].self, forKey: .off) ?? []
        on = try c.decodeIfPresent([String].self, forKey: .on) ?? []
        skills = try c.decodeIfPresent([String].self, forKey: .skills) ?? []
        skillAgents = try c.decodeIfPresent([String: [Backend]].self, forKey: .skillAgents) ?? [:]
        skillFolders = try c.decodeIfPresent([String].self, forKey: .skillFolders) ?? []
        skillFolderAgents = try c.decodeIfPresent([String: [Backend]].self, forKey: .skillFolderAgents) ?? [:]
    }
}

/// The keys `ToolSet.off` uses.
enum ToolKey {
    static func server(_ name: String) -> String { "server:" + name }
    static func connector(_ name: String) -> String { "connector:" + name }
    static func skill(_ name: String) -> String { "skill:" + name }
    static let codexApps = "apps:codex"
}

enum ToolScope: Hashable, Identifiable {
    /// `studios` is the one set every Studio shared before each had its own: a Studio without
    /// a set of its own still gets it until `ToolScopes.migrateStudios` copies it into each.
    case chatterbox, tag(String), hub(UUID), studios, studio(UUID), project(String), chats, agent(UUID), chat(UUID)
    var key: String {
        switch self {
        case .chatterbox: "chatterbox"
        case .tag(let slug): "tag:" + ContextTag.normalizeSlug(slug)
        case .hub(let id): "hub:" + id.uuidString
        case .studios: "studios"
        case .studio(let id): "studio:" + id.uuidString
        case .project(let folder): "project:" + RuntimePaths.normalize(folder)
        case .chats: "chats"
        case .agent(let id): "agent:" + id.uuidString
        case .chat(let id): "chat:" + id.uuidString
        }
    }
    var id: String { key }
}

/// What one chat gets, all levels applied.
struct EffectiveTools: Equatable {
    var servers: [ToolServer] = []
    var off: Set<String> = []
    var skills: [String] = []
    var skillAgents: [String: [Backend]] = [:]
    var skillFolders: [String] = []
    var skillFolderAgents: [String: [Backend]] = [:]

    var isEmpty: Bool { servers.isEmpty && off.isEmpty && skills.isEmpty && skillFolders.isEmpty }
    func skills(for backend: Backend) -> [String] { skills.filter { skillAgents[$0]?.contains(backend) ?? true } }
    func skillFolders(for backend: Backend) -> [String] { skillFolders.filter { skillFolderAgents[$0]?.contains(backend) ?? true } }
    func servers(for backend: Backend) -> [ToolServer] { servers.filter { $0.agents.contains(backend) } }
    func isOff(_ key: String) -> Bool { off.contains(key) }
}

enum ToolScopes {
    static var file: URL { RuntimePaths.data.appendingPathComponent("ToolScopes.json") }

    private static let loadLock = NSLock()
    private static var loadCache: (path: String, inode: UInt64, mtime: TimeInterval, size: UInt64, sets: [String: ToolSet])?

    static func load() -> [String: ToolSet] {
        let url = file
        let path = url.path
        let attrs = try? FileManager.default.attributesOfItem(atPath: path)
        let inode = (attrs?[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        let mtime = (attrs?[.modificationDate] as? Date)?.timeIntervalSinceReferenceDate ?? 0
        let size = (attrs?[.size] as? NSNumber)?.uint64Value ?? 0

        loadLock.lock()
        if let cached = loadCache, cached.path == path, cached.inode == inode, cached.mtime == mtime, cached.size == size {
            let result = cached.sets
            loadLock.unlock()
            return result
        }
        loadLock.unlock()

        let decoded: [String: ToolSet]
        if let data = try? Data(contentsOf: url) {
            decoded = (try? JSONDecoder().decode([String: ToolSet].self, from: data)) ?? [:]
        } else {
            decoded = [:]
        }

        loadLock.lock()
        loadCache = (path, inode, mtime, size, decoded)
        loadLock.unlock()
        return decoded
    }

    static func save(_ sets: [String: ToolSet]) throws {
        let kept = sets.filter { !$0.value.isEmpty }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoder.encode(kept).write(to: file, options: .atomic)
        loadLock.lock()
        loadCache = nil
        loadLock.unlock()
        Task { @MainActor in CodexAppServer.shared.scopesChanged() }
    }

    /// Optional lookup injected by the daemon/app so multi-scope Agent sessions inherit tools
    /// from ALL of their assigned Studios and Projects.
    @MainActor static var agentParentScopesLookup: ((UUID) -> [ToolScope])? = nil

    /// The levels a chat draws from: Chatterbox-wide, then active Context Tags (sorted),
    /// then active Hubs (sorted), then its Studio / project / standalone Chats baseline
    /// (or all assigned Studios/Projects for a Desk Agent), then its Agent (if any),
    /// then any per-chat overrides.
    @MainActor static func scopes(for session: ChatSession) -> [ToolScope] {
        var list: [ToolScope] = [.chatterbox]
        for slug in ContextTags.resolvedSlugs(for: session).sorted() {
            let tagScope = ToolScope.tag(slug)
            if !list.contains(tagScope) { list.append(tagScope) }
        }
        for hub in Hubs.resolved(for: session).all {
            let hubScope = ToolScope.hub(hub.id)
            if !list.contains(hubScope) { list.append(hubScope) }
        }
        if let agent = session.record.agentID, let parents = agentParentScopesLookup?(agent) {
            for parent in parents where parent != .chatterbox && !list.contains(parent) {
                list.append(parent)
            }
        }
        if let studio = session.record.studioID {
            if !list.contains(.studio(studio)) { list.append(.studio(studio)) }
        } else if let folder = projectFolder(of: session) {
            if !list.contains(.project(folder)) { list.append(.project(folder)) }
        } else if session.record.hubID == nil, session.record.agentID == nil {
            list.append(.chats)
        }
        if let agent = session.record.agentID { list.append(.agent(agent)) }
        list.append(.chat(session.id))
        return list
    }

    /// Where Chatterbox's organized skill packs live (`~/Library/Application Support/Chatterbox/SkillLibrary`).
    static var skillLibraryFolder: URL {
        RuntimePaths.data.appendingPathComponent("SkillLibrary", isDirectory: true)
    }

    /// Named skill packs available in `SkillLibrary/` (each subfolder holding one or more `SKILL.md` skills).
    static func skillLibraryPacks() -> [(name: String, path: String, skillCount: Int)] {
        let fm = FileManager.default
        let root = skillLibraryFolder.path
        guard let names = try? fm.contentsOfDirectory(atPath: root) else { return [] }
        return names.sorted().compactMap { name in
            guard !name.hasPrefix(".") else { return nil }
            let path = root + "/" + name
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else { return nil }
            let count = ChatSession.skillPaths([path]).count
            guard count > 0 else { return nil }
            return (name, path, count)
        }
    }

    /// The broader levels an Agent inherits from before its own `.agent(id)` set applies.
    static func agentParentScopes(for agent: Companion.DeskAgent) -> [ToolScope] {
        var list: [ToolScope] = [.chatterbox]
        for scope in agent.effectiveScopes {
            if scope.kind == "hub", let raw = scope.scopeID, let id = UUID(uuidString: raw) {
                let s = ToolScope.hub(id)
                if !list.contains(s) { list.append(s) }
            } else if scope.kind == "studio", let raw = scope.scopeID, let id = UUID(uuidString: raw) {
                let s = ToolScope.studio(id)
                if !list.contains(s) { list.append(s) }
            } else if scope.kind == "project", let folder = scope.scopeID, !folder.isEmpty {
                let s = ToolScope.project(folder)
                if !list.contains(s) { list.append(s) }
            }
        }
        return list
    }

    /// Legacy single-scope overload kept for compatibility.
    static func agentParentScopes(scopeKind: String, scopeID: String?) -> [ToolScope] {
        var list: [ToolScope] = [.chatterbox]
        if scopeKind == "hub", let raw = scopeID, let id = UUID(uuidString: raw) {
            list.append(.hub(id))
        } else if scopeKind == "studio", let raw = scopeID, let id = UUID(uuidString: raw) {
            list.append(.studio(id))
        } else if scopeKind == "project", let folder = scopeID, !folder.isEmpty {
            list.append(.project(folder))
        }
        return list
    }

    /// The project a chat belongs to: its own, or its worktree's, Sidechat's or sidequest's.
    @MainActor static func projectFolder(of session: ChatSession) -> String? {
        if let explicit = session.record.sidechatProjectFolder ?? session.convertedProjectScope ?? session.record.worktreeOf ?? session.record.projectFolder {
            return explicit
        }
        if session.record.hubID != nil, let folder = session.record.threadFolder {
            return folder
        }
        return nil
    }

    /// Every level's servers that are on, applying each level's `on` overrides, added servers,
    /// and `off` blocks in order from broadest to narrowest.
    static func effective(_ scopes: [ToolScope], sets: [String: ToolSet]) -> EffectiveTools {
        var result = EffectiveTools()
        for scope in scopes {
            guard let set = set(scope, in: sets) else { continue }
            result.off.subtract(set.on)
            for server in set.servers where server.enabled {
                result.off.remove(ToolKey.server(server.name))
                result.servers.removeAll { $0.name == server.name }
                result.servers.append(server)
            }
            for skillID in set.skills {
                result.off.remove(ToolKey.skill(skillID))
                result.skills.removeAll { $0 == skillID }
                result.skills.append(skillID)
                if let agents = set.skillAgents[skillID] {
                    result.skillAgents[skillID] = agents
                } else {
                    result.skillAgents.removeValue(forKey: skillID)
                }
            }
            result.off.formUnion(set.off)
            result.skillFolders += set.skillFolders.filter { !result.skillFolders.contains($0) }
            result.skillFolderAgents.merge(set.skillFolderAgents) { $1 }
        }
        result.servers.removeAll { result.off.contains(ToolKey.server($0.name)) }
        return result
    }

    /// A level's set; a Studio without its own still has the old shared one.
    static func set(_ scope: ToolScope, in sets: [String: ToolSet]) -> ToolSet? {
        if case .studio = scope, sets[scope.key] == nil { return sets[ToolScope.studios.key] }
        return sets[scope.key]
    }

    /// Gives each Studio its own copy of the old shared Studios set, then drops the shared one.
    /// Needs every Studio's id (archived ones too): one missing would lose its tools.
    @discardableResult static func migrateStudios(_ ids: [UUID]) throws -> Bool {
        var sets = load()
        guard !ids.isEmpty, let shared = sets.removeValue(forKey: ToolScope.studios.key) else { return false }
        for id in ids where sets[ToolScope.studio(id).key] == nil { sets[ToolScope.studio(id).key] = shared }
        try save(sets)
        return true
    }

    @MainActor static func effective(for session: ChatSession) -> EffectiveTools {
        var tools = effective(scopes(for: session), sets: load())
        if let server = session.sidechatServer {
            tools.servers.removeAll { $0.name == server.name }
            tools.servers.append(server)
        }
        return tools
    }

    /// Changes whenever what a chat would get changes, so its agent restarts or reloads.
    @MainActor static func fingerprint(for session: ChatSession) -> String {
        let tools = effective(for: session)
        guard !tools.isEmpty else { return "" }
        // Deterministic encoding: ToolServer.env/secretEnv and skillFolderAgents are Dictionaries,
        // which serialize in random hash order without .sortedKeys (causing keys to thrash every call).
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = (try? encoder.encode(Fingerprinted(tools))) ?? Data()
        return SHA256.hash(data: data).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    private struct Fingerprinted: Encodable {
        var servers: [ToolServer]
        var off: [String]
        var skills: [String]
        var skillAgents: [String: [String]]
        var skillFolders: [String]
        var skillFolderAgents: [String: [String]]
        init(_ t: EffectiveTools) {
            servers = t.servers
            off = t.off.sorted()
            skills = t.skills
            skillAgents = t.skillAgents.mapValues { $0.map(\.rawValue).sorted() }
            skillFolders = t.skillFolders
            skillFolderAgents = t.skillFolderAgents.mapValues { $0.map(\.rawValue).sorted() }
        }
    }
}
